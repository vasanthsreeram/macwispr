// macOS services for the Blood app: menu bar item, global shortcut, microphone,
// speech engine thread, clipboard and paste. No product logic lives here.
//
// Everything that happens is queued as an event. The Blood loop sleeps in mw_wait and
// then calls mw_next_event until it returns -1.
#import <AVFoundation/AVFoundation.h>
#import <Accelerate/Accelerate.h>
#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import <QuartzCore/QuartzCore.h>
#include "cohere_asr.h"
#include "paint.h"
#include <math.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

enum {
    EV_KEY_DOWN = 1, EV_KEY_UP = 2, EV_CANCEL = 3, EV_OPEN = 4, EV_QUIT = 5,
    EV_READY = 6, EV_LOAD_FAILED = 7, EV_PARTIAL = 8, EV_FINAL = 9, EV_FAILED = 10, EV_MIC_FAILED = 11, EV_FRAME = 12,
};

static const NSUInteger kRate = 16000;
static const NSUInteger kPartialWindow = 30 * kRate;

@interface MWHost : NSObject
@end

// Fixed-size C event ring buffer: zero Obj-C allocations on 120 Hz EV_FRAME ticks.
enum { EV_RING_CAP = 128 };
typedef struct {
    uint32_t kind;
    double value;
    char *text; // heap UTF-8 for rare string events (EV_PARTIAL/EV_FINAL/etc.), NULL for EV_FRAME/keys
    size_t len;
} MWEvent;

static MWHost *g_host;
static NSStatusItem *g_item;
static NSImage *g_icons[3];
static uint32_t g_icon_state = UINT32_MAX;

static os_unfair_lock g_ev_lock = OS_UNFAIR_LOCK_INIT;
static MWEvent g_ev_ring[EV_RING_CAP];
static uint32_t g_ev_head, g_ev_tail, g_ev_count;
static _Atomic bool g_wake_posted;

static dispatch_queue_t g_engine_q; // the C engine is not thread-safe
static dispatch_queue_t g_audio_q;  // audio hardware start/stop never blocks the main thread
static CohereAsrModel *g_model;     // touched only on g_engine_q
static EventHotKeyRef g_key, g_esc;
static uint32_t g_esc_key = kVK_Escape, g_esc_modifiers;

// Audio capture state (g_pcm_* guarded by g_pcm_lock; hardware engine touched only on g_audio_q)
static os_unfair_lock g_pcm_lock = OS_UNFAIR_LOCK_INIT;
static float *g_pcm_buf;
static size_t g_pcm_len, g_pcm_cap;
static AVAudioEngine *g_audio;
static AVAudioConverter *g_converter;
static AVAudioPCMBuffer *g_conv_out;
static bool g_audio_tapped;
static dispatch_source_t g_fake_timer;
static float *g_fake_pcm;
static size_t g_fake_len;
static NSString *g_fake_path;

static _Atomic bool g_recording;
static _Atomic float g_level;
static _Atomic bool g_partial_busy;
static _Atomic uint64_t g_take;            // a result from an older take is dropped
static _Atomic uint64_t g_want_final_take; // cancels queued partials once key is released
static volatile int g_cancel_partial;      // cooperative abort flag for an in-flight EV_PARTIAL
static NSString *g_model_dir;
static _Atomic uint64_t g_used; // counts uses of the model, for the idle timer
static const int64_t kIdleSeconds = 180;

// Cached paste key for current keyboard layout, invalidated on layout change.
static CGKeyCode g_paste_key = kVK_ANSI_V;
static bool g_paste_key_valid;

// Tests: a WAV file (16 kHz mono) instead of the microphone. The app then takes no shortcut, plays
// no sound, leaves the clipboard and other apps alone, and dictates once by itself.
static NSString *fake_mic(void) { return NSProcessInfo.processInfo.environment[@"MACWISPR_FAKE_MIC"]; }

static NSString *text_of(const uint8_t *p, uint64_t n) {
    return [[NSString alloc] initWithBytes:p length:(NSUInteger)n encoding:NSUTF8StringEncoding] ?: @"";
}

static void post_utf8(uint32_t kind, const char *utf8, size_t len, double value) {
    bool should_wake = false;
    char *copy = NULL;
    if (utf8 && len > 0) {
        copy = malloc(len);
        if (copy) memcpy(copy, utf8, len);
        else len = 0;
    }
    os_unfair_lock_lock(&g_ev_lock);
    if (kind == EV_FRAME && g_ev_count > 0) {
        uint32_t last = (g_ev_tail + EV_RING_CAP - 1) & (EV_RING_CAP - 1);
        if (g_ev_ring[last].kind == EV_FRAME) {
            os_unfair_lock_unlock(&g_ev_lock);
            free(copy);
            return;
        }
    }
    if (g_ev_count == EV_RING_CAP) {
        free(g_ev_ring[g_ev_head].text);
        g_ev_head = (g_ev_head + 1) & (EV_RING_CAP - 1);
        g_ev_count--;
    }
    g_ev_ring[g_ev_tail] = (MWEvent){.kind = kind, .value = value, .text = copy, .len = len};
    g_ev_tail = (g_ev_tail + 1) & (EV_RING_CAP - 1);
    g_ev_count++;
    if (!atomic_exchange(&g_wake_posted, true)) should_wake = true;
    os_unfair_lock_unlock(&g_ev_lock);

    if (should_wake) {
        // Wakes mw_wait, from any thread (coalesced while events are queued).
        [NSApp postEvent:[NSEvent otherEventWithType:NSEventTypeApplicationDefined location:NSZeroPoint modifierFlags:0 timestamp:0
                                        windowNumber:0 context:nil subtype:1 data1:0 data2:0] atStart:NO];
    }
}

static void post(uint32_t kind, NSString *text, double value) {
    if (!text || text.length == 0) { post_utf8(kind, NULL, 0, value); return; }
    const char *s = text.UTF8String;
    post_utf8(kind, s, s ? strlen(s) : 0, value);
}

// Pops one event. Returns the text length, or -1 when the queue is empty.
int64_t mw_next_event(uint32_t *kind, double *value, uint8_t *out, uint64_t cap) {
    MWEvent ev;
    os_unfair_lock_lock(&g_ev_lock);
    if (g_ev_count == 0) {
        atomic_store(&g_wake_posted, false);
        os_unfair_lock_unlock(&g_ev_lock);
        return -1;
    }
    ev = g_ev_ring[g_ev_head];
    g_ev_head = (g_ev_head + 1) & (EV_RING_CAP - 1);
    g_ev_count--;
    if (g_ev_count == 0) atomic_store(&g_wake_posted, false);
    os_unfair_lock_unlock(&g_ev_lock);

    *kind = ev.kind;
    *value = ev.value;
    size_t used = ev.len < (size_t)cap ? ev.len : (size_t)cap;
    if (used > 0 && ev.text) memcpy(out, ev.text, used);
    free(ev.text);
    return (int64_t)used;
}

@implementation MWHost
// Only offered while it is off.
- (BOOL)validateMenuItem:(NSMenuItem *)item { item.hidden = item.action == @selector(open:) && AXIsProcessTrusted(); return YES; }
- (void)open:(id)sender { post_utf8(EV_OPEN, NULL, 0, 0); }
- (void)quit:(id)sender { post_utf8(EV_QUIT, NULL, 0, 0); }
@end

static OSStatus on_hotkey(EventHandlerCallRef next, EventRef event, void *ctx) {
    EventHotKeyID which;
    GetEventParameter(event, kEventParamDirectObject, typeEventHotKeyID, NULL, sizeof which, NULL, &which);
    bool down = GetEventKind(event) == kEventHotKeyPressed;
    if (which.id == 1) post_utf8(down ? EV_KEY_DOWN : EV_KEY_UP, NULL, 0, 0);
    else if (which.id == 2 && down) post_utf8(EV_CANCEL, NULL, 0, 0);
    return noErr;
}

static void on_input_source_changed(CFNotificationCenterRef center, void *observer, CFNotificationName name,
                                    const void *object, CFDictionaryRef info) {
    (void)center; (void)observer; (void)name; (void)object; (void)info;
    g_paste_key_valid = false;
}

extern void mw_update_start(NSMenu *menu);
static void ensure_hud_panel(void);
static void prepare_audio_engine_async(void);

// The updater has put the new version in place.
void mw_quit_soon(void) { post_utf8(EV_QUIT, NULL, 0, 0); }

// Call once, on the main thread, before anything else.
void mw_start(void) {
    if (g_host) return;
    [NSApplication sharedApplication];
    NSApp.activationPolicy = NSApplicationActivationPolicyAccessory;
    g_engine_q = dispatch_queue_create("macwispr.engine", DISPATCH_QUEUE_SERIAL);
    dispatch_queue_attr_t audio_attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
    g_audio_q = dispatch_queue_create("macwispr.audio", audio_attr);
    g_host = [MWHost new];

    // Pre-allocate 30 s PCM buffer so normal dictations never reallocate on the audio thread.
    g_pcm_cap = kPartialWindow;
    g_pcm_buf = malloc(g_pcm_cap * sizeof(float));

    // Cache the three menu bar SF Symbols once.
    static NSString *const names[3] = {@"mic", @"mic.fill", @"ellipsis"};
    for (int i = 0; i < 3; i++) {
        g_icons[i] = [NSImage imageWithSystemSymbolName:names[i] accessibilityDescription:@"MacWispr"];
        g_icons[i].template = (i != 1);
    }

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
    CFNotificationCenterAddObserver(CFNotificationCenterGetDistributedCenter(), NULL, on_input_source_changed,
                                    kTISNotifySelectedKeyboardInputSourceChanged, NULL, CFNotificationSuspensionBehaviorDeliverImmediately);

    // Pre-warm the hidden HUD panel so the first hotkey press never pays NSPanel/NSVisualEffectView setup.
    ensure_hud_panel();
    // Pre-prepare the audio graph (never started while idle) or pre-read fake_mic WAV off the hotkey path.
    prepare_audio_engine_async();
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
            os_unfair_lock_lock(&g_ev_lock);
            bool has = g_ev_count > 0;
            os_unfair_lock_unlock(&g_ev_lock);
            if (has) return;
            NSEvent *e = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:until inMode:NSDefaultRunLoopMode dequeue:YES];
            if (!e) return;
            if (e.type == NSEventTypeApplicationDefined && e.subtype == 1) continue;
            [NSApp sendEvent:e];
        }
    }
}

// 0 idle, 1 recording, 2 writing.
void mw_set_icon(uint32_t state) {
    uint32_t s = state < 3 ? state : 0;
    if (s == g_icon_state) return;
    g_icon_state = s;
    g_item.button.image = g_icons[s];
    g_item.button.contentTintColor = (s == 1) ? NSColor.systemRedColor : nil;
}

// Dock icon only while the window is open.
void mw_set_dock(uint32_t visible) {
    [NSApp setActivationPolicy:visible ? NSApplicationActivationPolicyRegular : NSApplicationActivationPolicyAccessory];
    if (visible) [NSApp activateIgnoringOtherApps:YES];
}

// One dictation of 3.5 s without a key press.
static void rehearse(void) {
    post_utf8(EV_KEY_DOWN, NULL, 0, 0);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ post_utf8(EV_KEY_UP, NULL, 0, 0); });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 8 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ post_utf8(EV_QUIT, NULL, 0, 0); });
}

// ---- Engine -----------------------------------------------------------------

// Releases private GPU buffers and repacked weights after idle minutes while keeping compiled
// Metal pipelines and the mapped checkpoint alive (~3 ms reload on next hotkey press).
static void free_when_idle(void) {
    uint64_t mark = atomic_fetch_add(&g_used, 1) + 1;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, kIdleSeconds * NSEC_PER_SEC), g_engine_q, ^{
        if (mark != atomic_load(&g_used) || !g_model || atomic_load(&g_recording)) return;
        cohere_asr_trim_idle(g_model);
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

static void transcribe_buf(float *samples, size_t count, uint32_t kind, uint64_t take) {
    dispatch_async(g_engine_q, ^{
        // Never run a stale or superseded partial ahead of EV_FINAL!
        if (kind == EV_PARTIAL &&
            (take != atomic_load(&g_take) || atomic_load(&g_want_final_take) == take)) {
            atomic_store(&g_partial_busy, false);
            free(samples);
            return;
        }
        CFAbsoluteTime t = CFAbsoluteTimeGetCurrent();
        // The model invents a word for clips too short or too quiet to hold one.
        float peak = 0;
        if (count > 0) vDSP_maxmgv(samples, 1, &peak, (vDSP_Length)count);
        NSString *text = @"";
        NSString *error = nil;
        if (count >= kRate / 4 && peak >= 0.0005f) {
            CohereAsrOptions options = {"auto", "clean", 1};
            char *out = NULL;
            if (!open_model()) error = @(cohere_asr_last_error());
            else {
                if (kind == EV_PARTIAL) {
                    g_cancel_partial = 0;
                    if (take != atomic_load(&g_take) || atomic_load(&g_want_final_take) == take) {
                        g_cancel_partial = 1;
                        atomic_store(&g_partial_busy, false);
                        free(samples);
                        return;
                    }
                    cohere_asr_set_cancel_flag(g_model, &g_cancel_partial);
                } else {
                    cohere_asr_set_cancel_flag(g_model, NULL);
                }
                int trc = cohere_asr_transcribe(g_model, samples, count, &options, &out);
                cohere_asr_set_cancel_flag(g_model, NULL);
                if (trc == 5) {
                    // Cooperatively cancelled in favor of EV_FINAL / cancel: drop silently.
                    cohere_asr_free_text(out);
                    free(samples);
                    if (kind == EV_PARTIAL) atomic_store(&g_partial_busy, false);
                    return;
                }
                if (trc != 0) error = @(cohere_asr_last_error());
                else if (out) text = @(out) ?: @"";
            }
            cohere_asr_free_text(out);
        }
        free(samples);
        free_when_idle();
        if (kind == EV_PARTIAL) atomic_store(&g_partial_busy, false);
        if (take != atomic_load(&g_take)) return;
        if (error) { if (kind == EV_FINAL) post(EV_FAILED, error, 0); return; }
        text = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        post(kind, text, (CFAbsoluteTimeGetCurrent() - t) * 1000);
    });
}

// ---- Microphone -------------------------------------------------------------

static void hear(const float *x, size_t n) {
    if (n == 0) return;
    float rms = 0;
    vDSP_rmsqv(x, 1, &rms, (vDSP_Length)n);
    atomic_store(&g_level, rms);
    os_unfair_lock_lock(&g_pcm_lock);
    if (g_pcm_len + n > g_pcm_cap) {
        size_t next = g_pcm_cap ? g_pcm_cap * 2 : kPartialWindow;
        while (next < g_pcm_len + n) next *= 2;
        float *grown = realloc(g_pcm_buf, next * sizeof(float));
        if (grown) { g_pcm_buf = grown; g_pcm_cap = next; }
    }
    if (g_pcm_buf && g_pcm_len + n <= g_pcm_cap) {
        memcpy(g_pcm_buf + g_pcm_len, x, n * sizeof(float));
        g_pcm_len += n;
    }
    os_unfair_lock_unlock(&g_pcm_lock);
}

// Pre-loads the fake WAV on g_audio_q (cached by path) or prepares a dormant AVAudioEngine
// so mw_record_start() never blocks the main thread or cold-builds the graph.
static bool ensure_fake_wav_loaded(NSString *path) {
    if (g_fake_pcm && g_fake_path && [g_fake_path isEqualToString:path]) return true;
    NSError *error = nil;
    AVAudioFile *file = [[AVAudioFile alloc] initForReading:[NSURL fileURLWithPath:path] error:&error];
    if (!file || file.processingFormat.sampleRate != kRate) return false;
    AVAudioPCMBuffer *all = [[AVAudioPCMBuffer alloc] initWithPCMFormat:file.processingFormat frameCapacity:(AVAudioFrameCount)file.length];
    if (![file readIntoBuffer:all error:&error] || all.frameLength == 0) return false;
    float *copy = malloc(all.frameLength * sizeof(float));
    if (!copy) return false;
    memcpy(copy, all.floatChannelData[0], all.frameLength * sizeof(float));
    free(g_fake_pcm);
    g_fake_pcm = copy;
    g_fake_len = all.frameLength;
    g_fake_path = [path copy];
    return true;
}

// On g_audio_q only. Prepares AVAudioEngine + reusable converter/buffer without starting I/O.
static bool ensure_real_audio_prepared(void) {
    if (!g_audio) {
        g_audio = [AVAudioEngine new];
        [[NSNotificationCenter defaultCenter] addObserverForName:AVAudioEngineConfigurationChangeNotification
                                                          object:g_audio queue:nil usingBlock:^(NSNotification *n) {
            (void)n;
            dispatch_async(g_audio_q, ^{
                if (g_audio_tapped) { [g_audio.inputNode removeTapOnBus:0]; g_audio_tapped = false; }
                g_converter = nil;
                g_conv_out = nil;
            });
        }];
    }
    AVAudioInputNode *input = g_audio.inputNode;
    AVAudioFormat *from = [input outputFormatForBus:0];
    if (from.sampleRate <= 0 || from.channelCount == 0) return false;
    if (!g_converter) {
        AVAudioFormat *to = [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatFloat32 sampleRate:kRate channels:1 interleaved:NO];
        g_converter = [[AVAudioConverter alloc] initFromFormat:from toFormat:to];
        if (!g_converter) return false;
        AVAudioFrameCount cap = (AVAudioFrameCount)ceil(4096.0 * kRate / from.sampleRate) + 128;
        g_conv_out = [[AVAudioPCMBuffer alloc] initWithPCMFormat:to frameCapacity:cap];
    }
    if (!g_audio_tapped) {
        AVAudioConverter *conv = g_converter;
        AVAudioPCMBuffer *outBuf = g_conv_out;
        // Request a small tap quantum (256 frames ~= 5.3 ms @ 48 kHz) and reuse outBuf (0 allocs on audio thread).
        [input installTapOnBus:0 bufferSize:256 format:from block:^(AVAudioPCMBuffer *buffer, AVAudioTime *when) {
            (void)when;
            if (!atomic_load(&g_recording)) return;
            outBuf.frameLength = 0;
            __block bool given = false;
            NSError *error = nil;
            [conv convertToBuffer:outBuf error:&error withInputFromBlock:^AVAudioBuffer *(AVAudioPacketCount n, AVAudioConverterInputStatus *status) {
                (void)n;
                if (given) { *status = AVAudioConverterInputStatus_NoDataNow; return nil; }
                given = true;
                *status = AVAudioConverterInputStatus_HaveData;
                return buffer;
            }];
            if (error || outBuf.frameLength == 0) return;
            hear(outBuf.floatChannelData[0], outBuf.frameLength);
        }];
        g_audio_tapped = true;
    }
    [g_audio prepare];
    return true;
}

static void prepare_audio_engine_async(void) {
    NSString *fake = fake_mic();
    if (fake) {
        dispatch_async(g_audio_q, ^{ ensure_fake_wav_loaded(fake); });
        return;
    }
    // Never touch the microphone hardware unless permission is already granted;
    // prepare() stays dormant (no orange indicator, 0 idle CPU).
    if ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] == AVAuthorizationStatusAuthorized) {
        dispatch_async(g_audio_q, ^{ (void)ensure_real_audio_prepared(); });
    }
}

static void stop_fake_timer_on_audio_q(void) {
    if (g_fake_timer) {
        dispatch_source_cancel(g_fake_timer);
        g_fake_timer = nil;
    }
}

static void start_fake_mic_on_audio_q(NSString *path, uint64_t take) {
    stop_fake_timer_on_audio_q();
    if (!ensure_fake_wav_loaded(path)) {
        if (take == atomic_load(&g_take)) {
            atomic_store(&g_recording, false);
            post(EV_MIC_FAILED, @"unavailable", 0);
        }
        return;
    }
    const size_t chunk = kRate / 50; // 20 ms chunks
    __block size_t at = 0;
    // Deliver first 20 ms chunk immediately at t=0 (no lost first syllable / no 20 ms timer lag).
    if (atomic_load(&g_recording) && take == atomic_load(&g_take) && g_fake_len > 0) {
        size_t n = g_fake_len < chunk ? g_fake_len : chunk;
        hear(g_fake_pcm, n);
        at = n;
    }
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, g_audio_q);
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_MSEC), 20 * NSEC_PER_MSEC, 1 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(timer, ^{
        if (!atomic_load(&g_recording) || take != atomic_load(&g_take) || at >= g_fake_len) {
            stop_fake_timer_on_audio_q();
            return;
        }
        size_t rem = g_fake_len - at;
        size_t n = rem < chunk ? rem : chunk;
        hear(g_fake_pcm + at, n);
        at += n;
    });
    g_fake_timer = timer;
    dispatch_resume(timer);
}

static void start_real_mic_on_audio_q(uint64_t take) {
    if (!atomic_load(&g_recording) || take != atomic_load(&g_take)) return;
    if (!ensure_real_audio_prepared()) {
        atomic_store(&g_recording, false);
        post(EV_MIC_FAILED, @"unavailable", 0);
        return;
    }
    NSError *error = nil;
    if (!g_audio.running && ![g_audio startAndReturnError:&error]) {
        // Retry once after reset (handles device changes while dormant).
        if (g_audio_tapped) { [g_audio.inputNode removeTapOnBus:0]; g_audio_tapped = false; }
        [g_audio reset];
        g_converter = nil; g_conv_out = nil;
        if (!ensure_real_audio_prepared() || ![g_audio startAndReturnError:&error]) {
            atomic_store(&g_recording, false);
            post(EV_MIC_FAILED, @"unavailable", 0);
        }
    }
}

static void stop_mic_async(void) {
    atomic_store(&g_recording, false);
    atomic_store(&g_level, 0);
    if (g_esc) { UnregisterEventHotKey(g_esc); g_esc = NULL; }
    dispatch_async(g_audio_q, ^{
        stop_fake_timer_on_audio_q();
        if (g_audio && g_audio.running) {
            [g_audio stop];
            [g_converter reset];
        }
    });
}

void mw_record_start(void) {
    if (atomic_exchange(&g_recording, true)) return;
    uint64_t take = atomic_fetch_add(&g_take, 1) + 1;
    os_unfair_lock_lock(&g_pcm_lock);
    g_pcm_len = 0;
    os_unfair_lock_unlock(&g_pcm_lock);
    atomic_store(&g_level, 0);

    dispatch_async(g_engine_q, ^{ if (open_model()) cohere_asr_warm(g_model); });

    NSString *fake = fake_mic();
    if (fake) {
        dispatch_async(g_audio_q, ^{ start_fake_mic_on_audio_q(fake, take); });
        return;
    }

    AVAuthorizationStatus auth = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio];
    if (auth == AVAuthorizationStatusDenied || auth == AVAuthorizationStatusRestricted) {
        atomic_store(&g_recording, false);
        post(EV_MIC_FAILED, @"denied", 0);
        return;
    }
    if (auth == AVAuthorizationStatusNotDetermined) {
        [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL ok) {
            if (!ok) { atomic_store(&g_recording, false); post(EV_MIC_FAILED, @"denied", 0); }
            else dispatch_async(g_audio_q, ^{ start_real_mic_on_audio_q(take); });
        }];
    } else {
        dispatch_async(g_audio_q, ^{ start_real_mic_on_audio_q(take); });
    }
    // Escape cancels, and only while recording.
    EventHotKeyID escid = {'MWsp', 2};
    RegisterEventHotKey(g_esc_key, g_esc_modifiers, escid, GetEventDispatcherTarget(), 0, &g_esc);
}

void mw_record_cancel(void) {
    atomic_fetch_add(&g_take, 1);
    g_cancel_partial = 1;
    stop_mic_async();
}

void mw_record_stop(void) {
    if (!atomic_load(&g_recording)) return;
    uint64_t take = atomic_load(&g_take);
    atomic_store(&g_want_final_take, take);
    g_cancel_partial = 1;

    // Snapshot PCM and queue EV_FINAL BEFORE stopping audio hardware (0 main-thread block).
    size_t count = 0;
    float *pcm = NULL;
    os_unfair_lock_lock(&g_pcm_lock);
    count = g_pcm_len;
    if (count > 0 && g_pcm_buf) {
        pcm = malloc(count * sizeof(float));
        if (pcm) memcpy(pcm, g_pcm_buf, count * sizeof(float));
        else count = 0;
    }
    os_unfair_lock_unlock(&g_pcm_lock);

    stop_mic_async();
    transcribe_buf(pcm, count, EV_FINAL, take);
}

// Words so far, for the indicator. Skipped while the last request is running.
void mw_partial(void) {
    if (!atomic_load(&g_recording) || atomic_exchange(&g_partial_busy, true)) return;
    uint64_t take = atomic_load(&g_take);
    size_t count = 0;
    float *pcm = NULL;
    os_unfair_lock_lock(&g_pcm_lock);
    count = g_pcm_len < kPartialWindow ? g_pcm_len : kPartialWindow;
    if (count > 0 && g_pcm_buf) {
        size_t start = g_pcm_len - count;
        pcm = malloc(count * sizeof(float));
        if (pcm) memcpy(pcm, g_pcm_buf + start, count * sizeof(float));
        else count = 0;
    }
    os_unfair_lock_unlock(&g_pcm_lock);
    if (count == 0) { atomic_store(&g_partial_busy, false); return; }
    transcribe_buf(pcm, count, EV_PARTIAL, take);
}

double mw_level(void) { return atomic_load(&g_level); }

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

// The key that types "v" with Command held, so Dvorak pastes too (cached per input source).
static CGKeyCode paste_key(void) {
    if (g_paste_key_valid) return g_paste_key;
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
    g_paste_key = found;
    g_paste_key_valid = true;
    return found;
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
            (void)r; (void)around; (void)stop;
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

// One of the sounds that come with macOS (cached by name).
void mw_sound(const uint8_t *name, uint64_t n, double volume) {
    if (fake_mic() || volume < 0.001) return;
    static NSMutableDictionary<NSString *, NSSound *> *cache;
    if (!cache) cache = [NSMutableDictionary new];
    NSString *key = text_of(name, n);
    NSSound *sound = cache[key];
    if (!sound) {
        sound = [NSSound soundNamed:key];
        if (!sound) return;
        cache[key] = sound;
    }
    if (sound.playing) [sound stop];
    sound.volume = volume;
    [sound play];
}

// Replaces a file in one step, so a crash leaves the old or the new one. Returns 0 when it is written.
int32_t mw_write(const uint8_t *path, uint64_t n, const uint8_t *data, uint64_t size) {
    NSData *d = [NSData dataWithBytesNoCopy:(void *)data length:(NSUInteger)size freeWhenDone:NO];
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
    size_t n = MIN(strlen(s), (size_t)cap);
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
        [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL ok) { post_utf8(EV_OPEN, NULL, 0, 0); }];
        return;
    }
    [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"]];
}

void mw_ask_accessibility(void) {
    AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)@{(__bridge NSString *)kAXTrustedCheckOptionPrompt: @YES});
}

// ---- Recording window ---------------------------------------------------------------

// AppKit moves windows out from under the menu bar; this one belongs there.
@interface MWPanel : NSPanel
@end
@implementation MWPanel
- (NSRect)constrainFrameRect:(NSRect)rect toScreen:(NSScreen *)screen { (void)screen; return rect; }
@end

static MWPanel *g_panel;
static NSView *g_view;
static NSVisualEffectView *g_glass;
static CADisplayLink *g_link;
static int g_hud_island = -1;
static double g_hud_radius = -1.0;
static NSRect g_hud_frame;
static NSAppearance *g_dark_appearance;

// Direct 3-buffer CGBitmapContext ring -> CALayer.contents.
// Bypasses QuartzCore CABackingStore (eliminates 30ms CABackingStoreSynchronize stalls on macOS 26).
enum { HUD_RING_N = 3 };
static CGContextRef g_hud_ctx[HUD_RING_N];
static int g_hud_cw[HUD_RING_N], g_hud_ch[HUD_RING_N];
static int g_hud_slot;
static CGColorSpaceRef g_hud_cs;

static void hud_ring_release(void) {
    for (int i = 0; i < HUD_RING_N; i++) {
        if (g_hud_ctx[i]) { CGContextRelease(g_hud_ctx[i]); g_hud_ctx[i] = NULL; }
        g_hud_cw[i] = g_hud_ch[i] = 0;
    }
    if (g_view) g_view.layer.contents = nil;
}

static void hud_render_layer(double w, double h) {
    double scale = g_panel.backingScaleFactor > 0 ? g_panel.backingScaleFactor : 2.0;
    int pw = (int)lround(w * scale), ph = (int)lround(h * scale);
    if (pw < 1) pw = 1;
    if (ph < 1) ph = 1;
    int s = g_hud_slot;
    g_hud_slot = (g_hud_slot + 1) % HUD_RING_N;
    if (!g_hud_ctx[s] || g_hud_cw[s] != pw || g_hud_ch[s] != ph) {
        if (g_hud_ctx[s]) CGContextRelease(g_hud_ctx[s]);
        if (!g_hud_cs) g_hud_cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGColorSpaceRef cs = g_panel.colorSpace.CGColorSpace ?: g_hud_cs;
        g_hud_ctx[s] = CGBitmapContextCreate(NULL, pw, ph, 8, pw * 4, cs,
                                             (CGBitmapInfo)kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
        g_hud_cw[s] = pw;
        g_hud_ch[s] = ph;
    }
    CGContextRef cg = g_hud_ctx[s];
    if (!cg) return;
    CGContextSaveGState(cg);
    CGContextClearRect(cg, CGRectMake(0, 0, pw, ph));
    CGContextTranslateCTM(cg, 0, ph);
    CGContextScaleCTM(cg, scale, -scale);
    NSGraphicsContext *ngc = [NSGraphicsContext graphicsContextWithCGContext:cg flipped:YES];
    [g_panel.effectiveAppearance performAsCurrentDrawingAppearance:^{
        [NSGraphicsContext saveGraphicsState];
        NSGraphicsContext.currentContext = ngc;
        mw_paint_replay(0);
        [NSGraphicsContext restoreGraphicsState];
    }];
    CGContextRestoreGState(cg);
    CGImageRef img = CGBitmapContextCreateImage(cg);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    g_view.layer.contentsScale = scale;
    g_view.layer.contents = (__bridge id)img;
    [CATransaction commit];
    CGImageRelease(img);
}

@interface MWHost (Frames)
- (void)frame:(CADisplayLink *)link;
@end
@implementation MWHost (Frames)
- (void)frame:(CADisplayLink *)link { (void)link; post_utf8(EV_FRAME, NULL, 0, 0); }
@end

static void ensure_hud_panel(void) {
    if (g_panel) return;
    g_dark_appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    g_panel = [[MWPanel alloc] initWithContentRect:NSMakeRect(0, 0, 180, 40)
                                         styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                           backing:NSBackingStoreBuffered defer:NO];
    g_panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary | NSWindowCollectionBehaviorStationary;
    g_panel.opaque = NO;
    g_panel.backgroundColor = NSColor.clearColor;
    g_panel.hidesOnDeactivate = NO;
    g_panel.releasedWhenClosed = NO;
    g_panel.ignoresMouseEvents = YES;
    NSView *root = [NSView new];
    root.wantsLayer = YES;
    g_glass = [NSVisualEffectView new];
    g_glass.state = NSVisualEffectStateActive;
    g_glass.material = NSVisualEffectMaterialPopover;
    g_glass.wantsLayer = YES;
    g_glass.layer.cornerCurve = kCACornerCurveContinuous;
    g_glass.layer.masksToBounds = YES;
    g_view = [NSView new];
    g_view.wantsLayer = YES;
    g_view.layerContentsRedrawPolicy = NSViewLayerContentsRedrawNever;
    for (NSView *v in @[g_glass, g_view]) {
        v.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        [root addSubview:v];
    }
    g_panel.contentView = root;
    mw_paint_live = true;
}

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
    ensure_hud_panel();

    // Only touch WindowServer/AppKit properties when they actually change.
    int is_island = island ? 1 : 0;
    if (is_island != g_hud_island) {
        g_hud_island = is_island;
        g_panel.level = is_island ? NSMainMenuWindowLevel + 2 : NSFloatingWindowLevel;
        g_panel.hasShadow = !is_island;
        g_panel.appearance = is_island ? g_dark_appearance : nil;
        g_glass.hidden = is_island;
    }
    if (!is_island && fabs(radius - g_hud_radius) > 0.01) {
        g_hud_radius = radius;
        g_glass.layer.cornerRadius = radius;
    }

    NSRect visible = screen.visibleFrame, all = screen.frame;
    NSRect to = is_island
        ? NSMakeRect(round(NSMidX(all) - w / 2), NSMaxY(all) - h, w, h)
        : NSMakeRect(NSMidX(visible) - w / 2, NSMaxY(visible) - h - 10, w, h);
    if (!NSEqualRects(g_hud_frame, to)) {
        g_hud_frame = to;
        [g_panel setFrame:to display:NO];
    }
    hud_render_layer(w, h);
    if (!g_panel.visible) [g_panel orderFrontRegardless];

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

void mw_hud_hide(void) {
    [g_panel orderOut:nil];
    hud_ring_release();
}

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
    [s getBytes:out maxLength:(NSUInteger)cap usedLength:&used encoding:NSUTF8StringEncoding options:0 range:NSMakeRange(0, s.length) remainingRange:NULL];
    return (int64_t)used;
}

double mw_clock(void) { return CACurrentMediaTime(); }
double mw_unix_time(void) { return NSDate.date.timeIntervalSince1970; }

// Seconds east of UTC, so that days start at local midnight.
double mw_utc_offset(void) { return NSTimeZone.localTimeZone.secondsFromGMT; }
