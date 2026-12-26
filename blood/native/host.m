// macOS services for the Blood app: menu bar item, global shortcut, microphone,
// speech engine thread, clipboard and paste. No product logic lives here.
//
// Everything that happens is queued as an event. The Blood loop sleeps in mw_wait and
// then calls mw_next_event until it returns -1.
#import <AVFoundation/AVFoundation.h>
#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import <QuartzCore/QuartzCore.h>
#include "cohere_asr.h"
#include "paint.h"
#include <stdatomic.h>
#include <unistd.h>

enum {
    EV_KEY_DOWN = 1, EV_KEY_UP = 2, EV_CANCEL = 3, EV_OPEN = 4, EV_QUIT = 5,
    EV_READY = 6, EV_LOAD_FAILED = 7, EV_PARTIAL = 8, EV_FINAL = 9, EV_FAILED = 10, EV_MIC_FAILED = 11, EV_FRAME = 12, EV_CARET = 13,
};

static const NSUInteger kRate = 16000;
static const NSUInteger kPartialWindow = 30 * kRate;

@interface MWHost : NSObject
@end

static MWHost *g_host;
static NSStatusItem *g_item;
static NSMutableArray<NSDictionary *> *g_events; // guarded by itself
static dispatch_queue_t g_engine_q;              // the C engine is not thread-safe
static CohereAsrModel *g_model;                  // touched only on g_engine_q
static EventHotKeyRef g_key, g_esc;
static uint32_t g_esc_key = kVK_Escape, g_esc_modifiers;
static AVAudioEngine *g_audio;
static NSMutableData *g_pcm; // float samples, guarded by itself
static _Atomic float g_level;
static _Atomic bool g_partial_busy;
static _Atomic uint64_t g_take; // a result from an older take is dropped
static NSString *g_model_dir;
static _Atomic uint64_t g_used;  // counts uses of the model, for the idle timer
static const int64_t kIdleSeconds = 60;

// Tests: a WAV file (16 kHz mono) instead of the microphone. The app then takes no shortcut, plays
// no sound, leaves the clipboard and other apps alone, and dictates once by itself.
static NSString *fake_mic(void) { return NSProcessInfo.processInfo.environment[@"MACWISPR_FAKE_MIC"]; }

static NSString *text_of(const uint8_t *p, uint64_t n) {
    return [[NSString alloc] initWithBytes:p length:n encoding:NSUTF8StringEncoding] ?: @"";
}

static void post(uint32_t kind, NSString *text, double value) {
    @synchronized(g_events) {
        if (kind == EV_FRAME && [g_events.lastObject[@"k"] unsignedIntValue] == EV_FRAME) return;
        [g_events addObject:@{@"k": @(kind), @"t": text ?: @"", @"v": @(value)}];
    }
    if (kind != EV_FRAME && fake_mic()) fprintf(stderr, "event %u %.5f\n", kind, CACurrentMediaTime());
    // Wakes mw_wait, from any thread.
    [NSApp postEvent:[NSEvent otherEventWithType:NSEventTypeApplicationDefined location:NSZeroPoint modifierFlags:0 timestamp:0
                                    windowNumber:0 context:nil subtype:1 data1:0 data2:0] atStart:NO];
}

void mw_post(uint32_t kind, NSString *text, double value) { post(kind, text, value); }

// Pops one event. Returns the text length, or -1 when the queue is empty.
int64_t mw_next_event(uint32_t *kind, double *value, uint8_t *out, uint64_t cap) {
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
// Only offered while it is off.
- (BOOL)validateMenuItem:(NSMenuItem *)item { item.hidden = item.action == @selector(open:) && AXIsProcessTrusted(); return YES; }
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

extern void mw_update_start(NSMenu *menu);
extern bool mw_find_caret(pid_t front, CGRect *out);
extern void mw_caret_prepare(void);
extern void mw_caret_undo(void);
// The updater has put the new version in place.
void mw_quit_soon(void) { post(EV_QUIT, @"", 0); }

// Call once, on the main thread, before anything else.
void mw_start(void) {
    if (g_host) return;
    [NSApplication sharedApplication];
    NSApp.activationPolicy = NSApplicationActivationPolicyAccessory;
    g_events = [NSMutableArray new];
    g_pcm = [NSMutableData new];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ mw_sparks_prepare(); });
    g_engine_q = dispatch_queue_create("macwispr.engine", DISPATCH_QUEUE_SERIAL);
    g_host = [MWHost new];

    [NSApp finishLaunching];
    g_item = [NSStatusBar.systemStatusBar statusItemWithLength:NSSquareStatusItemLength];
    NSMenu *menu = [NSMenu new];
    [menu addItemWithTitle:@"Turn On Accessibility…" action:@selector(open:) keyEquivalent:@""].target = g_host;
    [menu addItem:NSMenuItem.separatorItem];
    [menu addItemWithTitle:@"Quit MacWispr" action:@selector(quit:) keyEquivalent:@"q"].target = g_host;
    mw_update_start(menu);
    g_item.menu = menu;

    EventTypeSpec types[] = {{kEventClassKeyboard, kEventHotKeyPressed}, {kEventClassKeyboard, kEventHotKeyReleased}};
    InstallEventHandler(GetEventDispatcherTarget(), on_hotkey, 2, types, NULL, NULL);
}

// True for the released app; previews have their own settings, data and shortcut.
uint32_t mw_released(void) { return [NSBundle.mainBundle.bundleIdentifier isEqual:@"com.vasanthsreeram.macwispr"]; }

// The dictation shortcut, with Carbon's modifier bits. Returns 1 when macOS accepted it.
uint32_t mw_shortcut(uint32_t key, uint32_t modifiers) {
    if (g_key) { UnregisterEventHotKey(g_key); g_key = NULL; }
    if (fake_mic()) return 1;
    EventHotKeyID keyid = {'MWsp', 1};
    if (RegisterEventHotKey(key, modifiers, keyid, GetEventDispatcherTarget(), 0, &g_key) != noErr) g_key = NULL;
    return g_key != NULL;
}

// The shortcut that throws a recording away. Taken only while recording.
void mw_cancel_shortcut(uint32_t key, uint32_t modifiers) { g_esc_key = key; g_esc_modifiers = modifiers; }

// Handles the system's events until something is queued for Blood, or `seconds` have passed.
void mw_wait(double seconds) {
    NSDate *until = seconds < 0 ? NSDate.distantFuture : [NSDate dateWithTimeIntervalSinceNow:seconds];
    for (;;) {
        @autoreleasepool {
            @synchronized(g_events) { if (g_events.count) return; }
            NSEvent *e = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:until inMode:NSDefaultRunLoopMode dequeue:YES];
            if (!e) return;
            [NSApp sendEvent:e];
        }
    }
}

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

// One dictation of 3.7 s without a key press.
static void rehearse(void) {
    post(EV_KEY_DOWN, @"", 0);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3700 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ post(EV_KEY_UP, @"", 0); });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 8 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ post(EV_QUIT, @"", 0); });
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
        if (fake_mic()) dispatch_async(dispatch_get_main_queue(), ^{ rehearse(); });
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

static void hear(const float *x, AVAudioFrameCount n) {
    float sum = 0;
    for (AVAudioFrameCount i = 0; i < n; i++) sum += x[i] * x[i];
    atomic_store(&g_level, sqrtf(sum / n));
    @synchronized(g_pcm) { [g_pcm appendBytes:x length:n * sizeof(float)]; }
}

static bool open_fake_mic(void) {
    NSError *error = nil;
    AVAudioFile *file = [[AVAudioFile alloc] initForReading:[NSURL fileURLWithPath:fake_mic()] error:&error];
    if (!file || file.processingFormat.sampleRate != kRate) return false;
    AVAudioPCMBuffer *all = [[AVAudioPCMBuffer alloc] initWithPCMFormat:file.processingFormat frameCapacity:(AVAudioFrameCount)file.length];
    if (![file readIntoBuffer:all error:&error]) return false;
    g_audio = [AVAudioEngine new];
    __block AVAudioFrameCount at = 0;
    [NSTimer scheduledTimerWithTimeInterval:0.02 repeats:YES block:^(NSTimer *t) {
        AVAudioFrameCount n = MIN(kRate / 50, all.frameLength - at);
        if (!g_audio || n == 0) { [t invalidate]; return; }
        hear(all.floatChannelData[0] + at, n);
        at += n;
    }];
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
        hear(out.floatChannelData[0], out.frameLength);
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
    if (!fake_mic()) RegisterEventHotKey(g_esc_key, g_esc_modifiers, escid, GetEventDispatcherTarget(), 0, &g_esc);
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
    static double last;
    if (getenv("MACWISPR_STILL")) { // tests: let everything come to rest between two drafts
        if (CACurrentMediaTime() - last < 1.1) return;
        last = CACurrentMediaTime();
    }
    if (!g_audio || atomic_exchange(&g_partial_busy, true)) return;
    NSData *pcm;
    @synchronized(g_pcm) {
        NSUInteger max = kPartialWindow * sizeof(float);
        NSUInteger n = MIN(g_pcm.length, max);
        pcm = [g_pcm subdataWithRange:NSMakeRange(g_pcm.length - n, n)];
    }
    transcribe(pcm, EV_PARTIAL, atomic_load(&g_take));
}

double mw_level(void) {
    if (fake_mic() && getenv("MACWISPR_STILL")) return 0; // a still waveform, so that only events change the picture
    return atomic_load(&g_level);
}

// ---- Clipboard and permissions ------------------------------------------------

enum { CLIP_TRANSIENT = 1, CLIP_CONCEALED = 2, CLIP_RESTORE = 4 };
static NSArray<NSPasteboardItem *> *g_clipboard; // the user's, while a transcript borrows it
static NSInteger g_clipboard_count;

static NSArray<NSPasteboardItem *> *copy_clipboard(NSPasteboard *board) {
    NSMutableArray *all = [NSMutableArray new];
    for (NSPasteboardItem *item in board.pasteboardItems) {
        NSPasteboardItem *copy = [NSPasteboardItem new];
        for (NSPasteboardType type in item.types) {
            NSData *data = [item dataForType:type];
            if (data) [copy setData:data forType:type];
        }
        [all addObject:copy];
    }
    return all;
}

// Puts text on the clipboard. With CLIP_RESTORE the user's own contents come back after 0.8 s,
// unless something else was copied by then.
void mw_copy(const uint8_t *text, uint64_t n, uint32_t flags) {
    if (fake_mic()) return;
    NSPasteboard *board = NSPasteboard.generalPasteboard;
    if (!(flags & CLIP_RESTORE)) g_clipboard = nil;
    else if (!g_clipboard || board.changeCount != g_clipboard_count) g_clipboard = copy_clipboard(board);
    NSPasteboardItem *item = [NSPasteboardItem new];
    [item setString:text_of(text, n) forType:NSPasteboardTypeString];
    if (flags & CLIP_TRANSIENT) [item setData:NSData.data forType:@"org.nspasteboard.TransientType"];
    if (flags & CLIP_CONCEALED) [item setData:NSData.data forType:@"org.nspasteboard.ConcealedType"];
    [board clearContents];
    [board writeObjects:@[item]];
    NSInteger count = g_clipboard_count = board.changeCount;
    if (!(flags & CLIP_RESTORE)) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 800 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        if (!g_clipboard || count != g_clipboard_count) return;
        if (board.changeCount == count) {
            [board clearContents];
            if (g_clipboard.count) [board writeObjects:g_clipboard];
        }
        g_clipboard = nil;
    });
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

// Looks for the cursor in the app in front and answers with a caret event: "x y w h", or nothing.
void mw_caret(void) {
    NSString *fake = NSProcessInfo.processInfo.environment[@"MACWISPR_FAKE_CARET"];
    if (fake_mic()) { post(EV_CARET, fake, 0); return; }
    pid_t front = NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        CGRect r;
        bool ok = mw_find_caret(front, &r);
        post(EV_CARET, ok ? [NSString stringWithFormat:@"%f %f %f %f", r.origin.x, r.origin.y, r.size.width, r.size.height] : @"", 0);
    });
}

// Bit 0: MacWispr may press keys in other apps. Bit 1: a password field is active.
uint32_t mw_typing(void) {
    if (fake_mic()) return 1;
    return (AXIsProcessTrusted() || CGPreflightPostEventAccess() ? 1 : 0) | (IsSecureEventInputEnabled() ? 2 : 0);
}

// Command-V.
void mw_paste(void) {
    if (fake_mic()) return;
    CGEventSourceRef source = CGEventSourceCreate(kCGEventSourceStateCombinedSessionState);
    CGKeyCode key = paste_key();
    for (int down = 1; down >= 0; down--) {
        CGEventRef e = CGEventCreateKeyboardEvent(source, key, down);
        CGEventSetFlags(e, kCGEventFlagMaskCommand);
        CGEventPost(kCGHIDEventTap, e);
        CFRelease(e);
    }
    if (source) CFRelease(source);
}

// Types the text one character at a time, away from the main thread.
void mw_type(const uint8_t *text, uint64_t n) {
    static dispatch_queue_t queue;
    if (!queue) queue = dispatch_queue_create("macwispr.type", DISPATCH_QUEUE_SERIAL);
    NSString *s = text_of(text, n);
    if (fake_mic()) return;
    dispatch_async(queue, ^{
        CGEventSourceRef source = CGEventSourceCreate(kCGEventSourceStateCombinedSessionState);
        [s enumerateSubstringsInRange:NSMakeRange(0, s.length) options:NSStringEnumerationByComposedCharacterSequences
                           usingBlock:^(NSString *sign, NSRange r, NSRange around, BOOL *stop) {
            UniChar c[16];
            NSUInteger k = MIN(sign.length, 16);
            [sign getCharacters:c range:NSMakeRange(0, k)];
            for (int down = 1; down >= 0; down--) {
                CGEventRef e = CGEventCreateKeyboardEvent(source, 0, down);
                if (down) CGEventKeyboardSetUnicodeString(e, k, c);
                CGEventPost(kCGHIDEventTap, e);
                CFRelease(e);
            }
            usleep(5000);
        }];
        if (source) CFRelease(source);
    });
}

// One of the sounds that come with macOS.
void mw_sound(const uint8_t *name, uint64_t n, double volume) {
    if (fake_mic() || volume < 0.001) return;
    NSSound *sound = [NSSound soundNamed:text_of(name, n)];
    if (!sound) return;
    if (sound.playing) [sound stop];
    sound.volume = volume;
    [sound play];
}

// Replaces a file in one step, so a crash leaves the old or the new one. Returns 0 when it is written.
int32_t mw_write(const uint8_t *path, uint64_t n, const uint8_t *data, uint64_t size) {
    NSData *d = [NSData dataWithBytesNoCopy:(void *)data length:size freeWhenDone:NO];
    return [d writeToFile:text_of(path, n) options:NSDataWritingAtomic error:nil] ? 0 : 1;
}

// Moves a damaged file aside, next to itself. Returns 0 when it is safe there.
int32_t mw_set_aside(const uint8_t *path, uint64_t n) {
    NSString *from = text_of(path, n);
    NSString *to = [NSString stringWithFormat:@"%@.corrupt-%@.json", from.stringByDeletingPathExtension, NSUUID.UUID.UUIDString];
    return [NSFileManager.defaultManager moveItemAtPath:from toPath:to error:nil] ? 0 : 1;
}

int64_t mw_uuid(uint8_t *out, uint64_t cap) {
    const char *s = NSUUID.UUID.UUIDString.UTF8String;
    size_t n = MIN(strlen(s), cap);
    memcpy(out, s, n);
    return (int64_t)n;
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

void mw_open_url(const uint8_t *url, uint64_t n) { [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:text_of(url, n)]]; }

// "MacWispr 1.4.0 · macOS 26.6", the first line of copied details.
int64_t mw_about_system(uint8_t *out, uint64_t cap) {
    NSString *s = [NSString stringWithFormat:@"MacWispr %@ · macOS %@", [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"dev",
                   NSProcessInfo.processInfo.operatingSystemVersionString];
    NSUInteger used = 0;
    [s getBytes:out maxLength:cap usedLength:&used encoding:NSUTF8StringEncoding options:0 range:NSMakeRange(0, s.length) remainingRange:NULL];
    return (int64_t)used;
}

void mw_ask_accessibility(void) {
    AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)@{(__bridge NSString *)kAXTrustedCheckOptionPrompt: @YES});
}

// ---- Recording window ---------------------------------------------------------------

// AppKit moves windows out from under the menu bar; this one belongs there.
@interface MWPanel : NSPanel
@end
@implementation MWPanel
- (NSRect)constrainFrameRect:(NSRect)rect toScreen:(NSScreen *)screen { return rect; }
@end

static MWPanel *g_panel;
static MWPaintView *g_view;
static NSVisualEffectView *g_glass;
static CADisplayLink *g_link;

@interface MWHost (Frames)
- (void)frame:(CADisplayLink *)link;
@end
@implementation MWHost (Frames)
- (void)frame:(CADisplayLink *)link { post(EV_FRAME, @"", 0); }
@end

NSPanel *mw_clear_panel(void) {
    MWPanel *p = [[MWPanel alloc] initWithContentRect:NSMakeRect(0, 0, 1, 1) styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                              backing:NSBackingStoreBuffered defer:NO];
    p.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary | NSWindowCollectionBehaviorStationary;
    p.opaque = NO;
    p.backgroundColor = NSColor.clearColor;
    p.hidesOnDeactivate = NO;
    p.releasedWhenClosed = NO;
    p.ignoresMouseEvents = YES;
    p.hasShadow = NO;
    return p;
}

NSRect mw_hud_frame(void) { return g_panel.frame; }

// The top left of the recording window in screen points, y down.
void mw_hud_origin(double *x, double *y) {
    *x = NSMinX(g_panel.frame);
    *y = NSMaxY(NSScreen.screens.firstObject.frame) - NSMaxY(g_panel.frame);
}

void mw_hud_alpha(double alpha) { if (g_panel.alphaValue != alpha) g_panel.alphaValue = alpha; }

// The notch of the main screen, or a zero width and the height of its menu bar.
void mw_notch(double *w, double *h) {
    NSScreen *s = NSScreen.mainScreen;
    if (s.safeAreaInsets.top > 0 && s.auxiliaryTopLeftArea.size.width > 0) {
        *w = NSMinX(s.auxiliaryTopRightArea) - NSMaxX(s.auxiliaryTopLeftArea);
        *h = s.safeAreaInsets.top;
    } else {
        *w = 0;
        *h = MAX(24, NSMaxY(s.frame) - NSMaxY(s.visibleFrame));
    }
}

// Shows the recording window, or moves it. The island covers the notch; a card hangs under the menu bar.
void mw_hud_show(double w, double h, uint32_t island, double radius) {
    NSScreen *screen = NSScreen.mainScreen;
    if (!g_panel) {
        g_panel = (MWPanel *)mw_clear_panel();
        NSView *root = [NSView new];
        g_glass = [NSVisualEffectView new];
        g_glass.state = NSVisualEffectStateActive;
        g_glass.material = NSVisualEffectMaterialPopover;
        g_glass.wantsLayer = YES;
        g_glass.layer.cornerCurve = kCACornerCurveContinuous;
        g_glass.layer.masksToBounds = YES;
        g_view = [MWPaintView new];
        for (NSView *v in @[g_glass, g_view]) {
            v.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
            [root addSubview:v];
        }
        g_panel.contentView = root;
        mw_paint_live = true;
    }
    g_panel.level = island ? NSMainMenuWindowLevel + 2 : NSFloatingWindowLevel;
    g_panel.hasShadow = !island;
    g_panel.appearance = island ? [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua] : nil;
    g_glass.hidden = island;
    g_glass.layer.cornerRadius = radius;
    NSRect visible = screen.visibleFrame, all = screen.frame;
    NSRect to = island ? NSMakeRect(round(NSMidX(all) - w / 2), NSMaxY(all) - h, w, h) : NSMakeRect(NSMidX(visible) - w / 2, NSMaxY(visible) - h - 10, w, h);
    if (!NSEqualRects(g_panel.frame, to)) [g_panel setFrame:to display:NO];
    if (!g_panel.visible) [g_panel orderFrontRegardless];
    g_view.needsDisplay = YES;
    // Tests: what the window shows, ten times a second.
    static double shot;
    static int shots;
    NSString *dir = fake_mic() ? NSProcessInfo.processInfo.environment[@"MACWISPR_SHOTS"] : nil;
    if (dir && CACurrentMediaTime() - shot > 0.1) {
        shot = CACurrentMediaTime();
        const char *path = [dir stringByAppendingFormat:@"/%03d.png", shots++].UTF8String;
        mw_paint_live = false;
        mw_paint_png(0, w, h, 2, island, (const uint8_t *)path, strlen(path));
        mw_paint_live = true;
    }
}

void mw_hud_hide(void) { [g_panel orderOut:nil]; }

// While on, every refresh of the screen queues a frame event.
void mw_frames(uint32_t on) {
    if (on && !g_link && g_panel) {
        g_link = [g_panel displayLinkWithTarget:g_host selector:@selector(frame:)];
        [g_link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    } else if (!on && g_link) {
        [g_link invalidate];
        g_link = nil;
    }
}

// A saved setting of this app, as text. Returns its length, or -1 when it was never set.
int64_t mw_setting(const uint8_t *name, uint64_t n, uint8_t *out, uint64_t cap) {
    id value = [NSUserDefaults.standardUserDefaults objectForKey:text_of(name, n)];
    // Shortcuts are saved as JSON data.
    if ([value isKindOfClass:NSData.class]) value = [[NSString alloc] initWithData:value encoding:NSUTF8StringEncoding];
    if (![value isKindOfClass:NSString.class] && ![value isKindOfClass:NSNumber.class]) return -1;
    NSString *s = [value description];
    NSUInteger used = 0;
    [s getBytes:out maxLength:cap usedLength:&used encoding:NSUTF8StringEncoding options:0 range:NSMakeRange(0, s.length) remainingRange:NULL];
    return (int64_t)used;
}

double mw_clock(void) { return CACurrentMediaTime(); }
double mw_unix_time(void) { return NSDate.date.timeIntervalSince1970; }

// Seconds east of UTC, so that days start at local midnight.
double mw_utc_offset(void) { return NSTimeZone.localTimeZone.secondsFromGMT; }
