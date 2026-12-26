// macOS services for the Blood app: menu bar item, global shortcut, microphone,
// speech engine thread, clipboard and paste. No product logic lives here.
//
// Everything that happens is queued as an event; one byte on a pipe wakes the
// Blood event loop, which then calls mw_next_event until it returns -1.
#import <AVFoundation/AVFoundation.h>
#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#include "cohere_asr.h"
#include <fcntl.h>
#include <stdatomic.h>
#include <unistd.h>

enum {
    EV_KEY_DOWN = 1, EV_KEY_UP = 2, EV_CANCEL = 3, EV_OPEN = 4, EV_QUIT = 5,
    EV_READY = 6, EV_LOAD_FAILED = 7, EV_PARTIAL = 8, EV_FINAL = 9, EV_FAILED = 10, EV_MIC_FAILED = 11,
};

static const NSUInteger kRate = 16000;
static const NSUInteger kPartialWindow = 30 * kRate;

@interface MWHost : NSObject
@end

static MWHost *g_host;
static NSStatusItem *g_item;
static int g_pipe[2] = {-1, -1};
static NSMutableArray<NSDictionary *> *g_events; // guarded by itself
static dispatch_queue_t g_engine_q;              // the C engine is not thread-safe
static CohereAsrModel *g_model;                  // touched only on g_engine_q
static EventHotKeyRef g_key, g_esc;
static AVAudioEngine *g_audio;
static NSMutableData *g_pcm; // float samples, guarded by itself
static _Atomic float g_level;
static _Atomic bool g_partial_busy;
static _Atomic uint64_t g_take; // a result from an older take is dropped
static NSString *g_model_dir;
static _Atomic uint64_t g_used;  // counts uses of the model, for the idle timer
static const int64_t kIdleSeconds = 60;

static NSString *text_of(const uint8_t *p, uint64_t n) {
    return [[NSString alloc] initWithBytes:p length:n encoding:NSUTF8StringEncoding] ?: @"";
}

static void post(uint32_t kind, NSString *text, double value) {
    @synchronized(g_events) {
        [g_events addObject:@{@"k": @(kind), @"t": text ?: @"", @"v": @(value)}];
    }
    char one = 1;
    (void)!write(g_pipe[1], &one, 1);
}

// Pops one event. Returns the text length, or -1 when the queue is empty.
int64_t mw_next_event(uint32_t *kind, double *value, uint8_t *out, uint64_t cap) {
    char drain[64];
    while (read(g_pipe[0], drain, sizeof drain) > 0) {}
    NSDictionary *e;
    @synchronized(g_events) {
        if (g_events.count == 0) return -1;
        e = g_events[0];
        [g_events removeObjectAtIndex:0];
    }
    *kind = [e[@"k"] unsignedIntValue];
    *value = [e[@"v"] doubleValue];
    NSString *s = e[@"t"];
    NSUInteger used = 0;
    [s getBytes:out maxLength:cap usedLength:&used encoding:NSUTF8StringEncoding options:0
          range:NSMakeRange(0, s.length) remainingRange:NULL];
    return (int64_t)used;
}

@implementation MWHost
- (void)open:(id)sender { post(EV_OPEN, @"", 0); }
- (void)quit:(id)sender { post(EV_QUIT, @"", 0); }
@end

static OSStatus on_hotkey(EventHandlerCallRef next, EventRef event, void *ctx) {
    EventHotKeyID which;
    GetEventParameter(event, kEventParamDirectObject, typeEventHotKeyID, NULL, sizeof which, NULL, &which);
    bool down = GetEventKind(event) == kEventHotKeyPressed;
    if (which.id == 1) post(down ? EV_KEY_DOWN : EV_KEY_UP, @"", 0);
    else if (which.id == 2 && down) post(EV_CANCEL, @"", 0);
    return noErr;
}

// Returns the wake pipe, or -1. Call on the main thread after the app has a window.
int32_t mw_start(void) {
    if (g_host) return g_pipe[0];
    if (pipe(g_pipe) != 0) return -1;
    for (int i = 0; i < 2; i++) {
        fcntl(g_pipe[i], F_SETFL, O_NONBLOCK);
        fcntl(g_pipe[i], F_SETFD, FD_CLOEXEC);
    }
    g_events = [NSMutableArray new];
    g_pcm = [NSMutableData new];
    g_engine_q = dispatch_queue_create("macwispr.engine", DISPATCH_QUEUE_SERIAL);
    g_host = [MWHost new];

    g_item = [NSStatusBar.systemStatusBar statusItemWithLength:NSSquareStatusItemLength];
    NSMenu *menu = [NSMenu new];
    [menu addItemWithTitle:@"Open MacWispr" action:@selector(open:) keyEquivalent:@""].target = g_host;
    [menu addItem:NSMenuItem.separatorItem];
    [menu addItemWithTitle:@"Quit MacWispr" action:@selector(quit:) keyEquivalent:@"q"].target = g_host;
    g_item.menu = menu;

    EventTypeSpec types[] = {{kEventClassKeyboard, kEventHotKeyPressed}, {kEventClassKeyboard, kEventHotKeyReleased}};
    InstallEventHandler(GetEventDispatcherTarget(), on_hotkey, 2, types, NULL, NULL);
    // Shift-Option-Space: the Swift app has Option-Space, and macOS itself uses
    // Control-Option-Space to switch the input source.
    EventHotKeyID keyid = {'MWsp', 1};
    if (RegisterEventHotKey(kVK_Space, shiftKey | optionKey, keyid, GetEventDispatcherTarget(), 0, &g_key) != noErr) g_key = NULL;
    return g_pipe[0];
}

uint32_t mw_shortcut_ok(void) { return g_key != NULL; }

// 0 idle, 1 recording, 2 writing.
void mw_set_icon(uint32_t state) {
    NSString *name = state == 1 ? @"mic.fill" : state == 2 ? @"ellipsis" : @"mic";
    NSImage *image = [NSImage imageWithSystemSymbolName:name accessibilityDescription:@"MacWispr"];
    image.template = state != 1;
    g_item.button.image = image;
    g_item.button.contentTintColor = state == 1 ? NSColor.systemRedColor : nil;
}

// Dock icon only while the window is open.
void mw_set_dock(uint32_t visible) {
    [NSApp setActivationPolicy:visible ? NSApplicationActivationPolicyRegular : NSApplicationActivationPolicyAccessory];
    if (visible) [NSApp activateIgnoringOtherApps:YES];
}

// ---- Engine -----------------------------------------------------------------

// Loading takes about 0.2 s and the loaded model holds about 0.9 GB, so it is
// closed after a minute without use and opened again when recording starts.
static void free_when_idle(void) {
    uint64_t mark = atomic_fetch_add(&g_used, 1) + 1;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, kIdleSeconds * NSEC_PER_SEC), g_engine_q, ^{
        if (mark != atomic_load(&g_used) || !g_model) return;
        cohere_asr_close(g_model);
        g_model = NULL;
    });
}

// On g_engine_q only.
static bool open_model(void) {
    if (g_model) return true;
    g_model = cohere_asr_open(g_model_dir.fileSystemRepresentation);
    if (!g_model) return false;
    // Build the Metal pipelines before the first dictation.
    float *tone = malloc(kRate * sizeof(float));
    for (NSUInteger i = 0; i < kRate; i++) tone[i] = 0.01f * sinf(i * 0.0864f);
    CohereAsrOptions options = {"en", "clean", 1};
    char *out = NULL;
    cohere_asr_transcribe(g_model, tone, kRate, &options, &out);
    cohere_asr_free_text(out);
    free(tone);
    return true;
}

void mw_load(const uint8_t *dir, uint64_t n) {
    NSString *path = text_of(dir, n);
    dispatch_async(g_engine_q, ^{
        g_model_dir = path;
        CFAbsoluteTime t = CFAbsoluteTimeGetCurrent();
        if (!open_model()) { post(EV_LOAD_FAILED, @(cohere_asr_last_error()), 0); return; }
        post(EV_READY, @(cohere_asr_backend_name(g_model)), (CFAbsoluteTimeGetCurrent() - t) * 1000);
        free_when_idle();
    });
}

static void transcribe(NSData *pcm, uint32_t kind, uint64_t take) {
    dispatch_async(g_engine_q, ^{
        CFAbsoluteTime t = CFAbsoluteTimeGetCurrent();
        const float *samples = pcm.bytes;
        size_t count = pcm.length / sizeof(float);
        // The model invents a word for clips too short or too quiet to hold one.
        float peak = 0;
        for (size_t i = 0; i < count; i++) peak = fmaxf(peak, fabsf(samples[i]));
        NSString *text = @"";
        NSString *error = nil;
        if (count >= kRate / 4 && peak >= 0.0005f) {
            CohereAsrOptions options = {"auto", "clean", 1};
            char *out = NULL;
            if (!open_model()) error = @(cohere_asr_last_error());
            else if (cohere_asr_transcribe(g_model, samples, count, &options, &out) != 0) error = @(cohere_asr_last_error());
            else if (out) text = @(out) ?: @"";
            cohere_asr_free_text(out);
        }
        free_when_idle();
        if (kind == EV_PARTIAL) atomic_store(&g_partial_busy, false);
        if (take != atomic_load(&g_take)) return;
        if (error) { if (kind == EV_FINAL) post(EV_FAILED, error, 0); return; }
        text = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        post(kind, text, (CFAbsoluteTimeGetCurrent() - t) * 1000);
    });
}

// ---- Microphone -------------------------------------------------------------

// Tests: a WAV file (16 kHz mono) instead of the microphone, and no clipboard writes.
static NSString *fake_mic(void) { return NSProcessInfo.processInfo.environment[@"MACWISPR_FAKE_MIC"]; }

static bool open_fake_mic(void) {
    NSError *error = nil;
    AVAudioFile *file = [[AVAudioFile alloc] initForReading:[NSURL fileURLWithPath:fake_mic()] error:&error];
    if (!file || file.processingFormat.sampleRate != kRate) return false;
    AVAudioPCMBuffer *all = [[AVAudioPCMBuffer alloc] initWithPCMFormat:file.processingFormat frameCapacity:(AVAudioFrameCount)file.length];
    if (![file readIntoBuffer:all error:&error]) return false;
    @synchronized(g_pcm) { [g_pcm appendBytes:all.floatChannelData[0] length:all.frameLength * sizeof(float)]; }
    atomic_store(&g_level, 0.06f);
    g_audio = [AVAudioEngine new];
    return true;
}

static bool open_mic(void) {
    if (fake_mic()) return open_fake_mic();
    g_audio = [AVAudioEngine new];
    AVAudioInputNode *input = g_audio.inputNode;
    AVAudioFormat *from = [input outputFormatForBus:0];
    if (from.sampleRate <= 0 || from.channelCount == 0) return false;
    AVAudioFormat *to = [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatFloat32 sampleRate:kRate channels:1 interleaved:NO];
    AVAudioConverter *converter = [[AVAudioConverter alloc] initFromFormat:from toFormat:to];
    if (!converter) return false;
    [input installTapOnBus:0 bufferSize:1024 format:from block:^(AVAudioPCMBuffer *buffer, AVAudioTime *when) {
        AVAudioFrameCount cap = (AVAudioFrameCount)(buffer.frameLength * kRate / from.sampleRate) + 64;
        AVAudioPCMBuffer *out = [[AVAudioPCMBuffer alloc] initWithPCMFormat:to frameCapacity:cap];
        __block bool given = false;
        NSError *error = nil;
        [converter convertToBuffer:out error:&error withInputFromBlock:^AVAudioBuffer *(AVAudioPacketCount n, AVAudioConverterInputStatus *status) {
            if (given) { *status = AVAudioConverterInputStatus_NoDataNow; return nil; }
            given = true;
            *status = AVAudioConverterInputStatus_HaveData;
            return buffer;
        }];
        if (error || out.frameLength == 0) return;
        const float *x = out.floatChannelData[0];
        float sum = 0;
        for (AVAudioFrameCount i = 0; i < out.frameLength; i++) sum += x[i] * x[i];
        atomic_store(&g_level, sqrtf(sum / out.frameLength));
        @synchronized(g_pcm) { [g_pcm appendBytes:x length:out.frameLength * sizeof(float)]; }
    }];
    NSError *error = nil;
    return [g_audio startAndReturnError:&error];
}

static void close_mic(void) {
    if (!fake_mic()) [g_audio.inputNode removeTapOnBus:0];
    [g_audio stop];
    g_audio = nil;
    atomic_store(&g_level, 0);
    if (g_esc) { UnregisterEventHotKey(g_esc); g_esc = NULL; }
}

void mw_record_start(void) {
    if (g_audio) return;
    atomic_fetch_add(&g_take, 1);
    @synchronized(g_pcm) { g_pcm.length = 0; }
    dispatch_async(g_engine_q, ^{ open_model(); });
    if (!fake_mic()) [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL ok) {
        if (!ok) post(EV_MIC_FAILED, @"denied", 0);
    }];
    if (!fake_mic() && [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] == AVAuthorizationStatusDenied) return;
    if (!open_mic()) { close_mic(); post(EV_MIC_FAILED, @"unavailable", 0); return; }
    // Escape cancels, and only while recording.
    EventHotKeyID escid = {'MWsp', 2};
    RegisterEventHotKey(kVK_Escape, 0, escid, GetEventDispatcherTarget(), 0, &g_esc);
}

void mw_record_cancel(void) {
    atomic_fetch_add(&g_take, 1);
    close_mic();
}

void mw_record_stop(void) {
    if (!g_audio) return;
    close_mic();
    NSData *pcm;
    @synchronized(g_pcm) { pcm = [g_pcm copy]; }
    transcribe(pcm, EV_FINAL, atomic_load(&g_take));
}

// Words so far, for the indicator. Skipped while the last request is running.
void mw_partial(void) {
    if (!g_audio || atomic_exchange(&g_partial_busy, true)) return;
    NSData *pcm;
    @synchronized(g_pcm) {
        NSUInteger max = kPartialWindow * sizeof(float);
        NSUInteger n = MIN(g_pcm.length, max);
        pcm = [g_pcm subdataWithRange:NSMakeRange(g_pcm.length - n, n)];
    }
    transcribe(pcm, EV_PARTIAL, atomic_load(&g_take));
}

double mw_level(void) { return atomic_load(&g_level); }

// ---- Clipboard and permissions ------------------------------------------------

void mw_copy(const uint8_t *text, uint64_t n) {
    [NSPasteboard.generalPasteboard clearContents];
    [NSPasteboard.generalPasteboard setString:text_of(text, n) forType:NSPasteboardTypeString];
}

// The key that types "v" with Command held, so Dvorak pastes too.
static CGKeyCode paste_key(void) {
    TISInputSourceRef source = TISCopyCurrentKeyboardLayoutInputSource();
    CFDataRef data = source ? TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) : NULL;
    CGKeyCode found = kVK_ANSI_V;
    if (data) {
        const UCKeyboardLayout *layout = (const UCKeyboardLayout *)CFDataGetBytePtr(data);
        for (int pass = -1; pass < 128; pass++) {
            CGKeyCode code = pass < 0 ? kVK_ANSI_V : (CGKeyCode)pass;
            UInt32 dead = 0; UniChar c[4]; UniCharCount len = 0;
            UCKeyTranslate(layout, code, kUCKeyActionDown, (cmdKey >> 8) & 0xFF, LMGetKbdType(), kUCKeyTranslateNoDeadKeysMask, &dead, 4, &len, c);
            if (len == 1 && (c[0] == 'v' || c[0] == 'V')) { found = code; break; }
        }
    }
    if (source) CFRelease(source);
    return found;
}

// 0 pasted, 1 copied because Accessibility is off, 2 copied because a password field is active.
uint32_t mw_paste(const uint8_t *text, uint64_t n) {
    if (fake_mic()) return 1;
    mw_copy(text, n);
    if (!AXIsProcessTrusted()) return 1;
    if (IsSecureEventInputEnabled()) return 2;
    CGEventSourceRef source = CGEventSourceCreate(kCGEventSourceStateCombinedSessionState);
    CGKeyCode key = paste_key();
    for (int down = 1; down >= 0; down--) {
        CGEventRef e = CGEventCreateKeyboardEvent(source, key, down);
        CGEventSetFlags(e, kCGEventFlagMaskCommand);
        CGEventPost(kCGHIDEventTap, e);
        CFRelease(e);
    }
    CFRelease(source);
    return 0;
}

// Bit 0: microphone allowed. Bit 1: Accessibility allowed.
uint32_t mw_permissions(void) {
    uint32_t bits = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] == AVAuthorizationStatusAuthorized;
    return bits | (AXIsProcessTrusted() ? 2 : 0);
}

void mw_ask_microphone(void) {
    if ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] == AVAuthorizationStatusNotDetermined) {
        [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL ok) { post(EV_OPEN, @"", 0); }];
        return;
    }
    [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"]];
}

void mw_ask_accessibility(void) {
    AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)@{(__bridge NSString *)kAXTrustedCheckOptionPrompt: @YES});
}

// Bottom centre of the screen with the pointer, for a window of w x h points.
void mw_hud_origin(double w, double h, double *x, double *y) {
    NSPoint mouse = NSEvent.mouseLocation;
    NSScreen *screen = NSScreen.mainScreen;
    for (NSScreen *s in NSScreen.screens) if (NSPointInRect(mouse, s.frame)) screen = s;
    NSRect f = screen.visibleFrame;
    *x = NSMidX(f) - w / 2;
    *y = NSMinY(f) + 24;
}

double mw_unix_time(void) { return NSDate.date.timeIntervalSince1970; }

// Seconds east of UTC, so that days start at local midnight.
double mw_utc_offset(void) { return NSTimeZone.localTimeZone.secondsFromGMT; }
