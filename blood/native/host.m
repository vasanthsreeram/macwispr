// macOS services for the Blood app: menu bar item, global shortcut, microphone,
// speech engine thread, clipboard and paste. No product logic lives here.
//
// Everything that happens is queued as an event. The Blood loop sleeps in mw_wait and
// then calls mw_next_event until it returns -1.
#import <AVFoundation/AVFoundation.h>
#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import <QuartzCore/QuartzCore.h>
#include "audio.h"
#include "paint.h"
#include "transcribe.h"
#include <math.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

enum {
    EV_KEY_DOWN = 1, EV_KEY_UP = 2, EV_CANCEL = 3, EV_OPEN = 4, EV_QUIT = 5,
    EV_READY = 6, EV_LOAD_FAILED = 7, EV_PARTIAL = 8, EV_FINAL = 9, EV_FAILED = 10, EV_MIC_FAILED = 11, EV_FRAME = 12, EV_CARET = 13,
    EV_DEVICES_CHANGED = 22,
};

@interface MWHost : NSObject
@end

// C event ring buffer: no allocations on 120 Hz EV_FRAME ticks. It grows when nobody reads, as while a menu
// is open, because a finished text or a part of a meeting must never be dropped.
enum { EV_RING_START = 128 };
typedef struct {
    uint32_t kind;
    double value;
    char *text; // heap UTF-8 for rare string events (EV_PARTIAL/EV_FINAL/etc.), NULL for EV_FRAME/keys
    size_t len;
} MWEvent;

static MWHost *g_host;
static os_unfair_lock g_ev_lock = OS_UNFAIR_LOCK_INIT;
static MWEvent g_ev_first[EV_RING_START], *g_ev_ring = g_ev_first;
static uint32_t g_ev_cap = EV_RING_START; // a power of two
static uint32_t g_ev_head, g_ev_tail, g_ev_count;
static _Atomic bool g_wake_posted;

static EventHotKeyRef g_key, g_esc;
static uint32_t g_esc_key = kVK_Escape, g_esc_modifiers;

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
    if ((kind == EV_FRAME || kind == EV_DEVICES_CHANGED) && g_ev_count > 0) {
        uint32_t last = (g_ev_tail + g_ev_cap - 1) & (g_ev_cap - 1);
        if (g_ev_ring[last].kind == kind) {
            os_unfair_lock_unlock(&g_ev_lock);
            free(copy);
            return;
        }
    }
    if (g_ev_count == g_ev_cap) {
        MWEvent *more = malloc(2 * g_ev_cap * sizeof *more);
        if (!more) { os_unfair_lock_unlock(&g_ev_lock); free(copy); return; }
        for (uint32_t i = 0; i < g_ev_count; i++) more[i] = g_ev_ring[(g_ev_head + i) & (g_ev_cap - 1)];
        if (g_ev_ring != g_ev_first) free(g_ev_ring);
        g_ev_ring = more;
        g_ev_head = 0;
        g_ev_tail = g_ev_count;
        g_ev_cap *= 2;
    }
    g_ev_ring[g_ev_tail] = (MWEvent){.kind = kind, .value = value, .text = copy, .len = len};
    g_ev_tail = (g_ev_tail + 1) & (g_ev_cap - 1);
    g_ev_count++;
    if (!atomic_exchange(&g_wake_posted, true)) should_wake = true;
    os_unfair_lock_unlock(&g_ev_lock);
    if (kind != EV_FRAME && fake_mic()) fprintf(stderr, "event %u %.5f\n", kind, CACurrentMediaTime());

    if (should_wake) {
        // Wakes mw_wait, from any thread (coalesced while events are queued).
        [NSApp postEvent:[NSEvent otherEventWithType:NSEventTypeApplicationDefined location:NSZeroPoint modifierFlags:0 timestamp:0
                                        windowNumber:0 context:nil subtype:1 data1:0 data2:0] atStart:NO];
    }
}

void mw_host_post_utf8(uint32_t kind, const char *utf8, size_t len, double value) {
    post_utf8(kind, utf8, len, value);
}

void mw_post(uint32_t kind, NSString *text, double value) { const char *u = text.UTF8String; post_utf8(kind, u, u ? strlen(u) : 0, value); }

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
    g_ev_head = (g_ev_head + 1) & (g_ev_cap - 1);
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
@end

static OSStatus on_hotkey(EventHandlerCallRef next, EventRef event, void *ctx) {
    EventHotKeyID which;
    GetEventParameter(event, kEventParamDirectObject, typeEventHotKeyID, NULL, sizeof which, NULL, &which);
    bool down = GetEventKind(event) == kEventHotKeyPressed;
    if (which.id == 1) post_utf8(down ? EV_KEY_DOWN : EV_KEY_UP, NULL, 0, 0);
    else if (which.id == 2 && down) post_utf8(EV_CANCEL, NULL, 0, 0);
    return noErr;
}

void mw_host_arm_cancel_key(bool arm) {
    if (arm) {
        if (!g_esc && !fake_mic()) {
            EventHotKeyID escid = {'MWsp', 2};
            RegisterEventHotKey(g_esc_key, g_esc_modifiers, escid, GetEventDispatcherTarget(), 0, &g_esc);
        }
    } else if (g_esc) {
        UnregisterEventHotKey(g_esc);
        g_esc = NULL;
    }
}

static void on_input_source_changed(CFNotificationCenterRef center, void *observer, CFNotificationName name,
                                    const void *object, CFDictionaryRef info) {
    (void)center; (void)observer; (void)name; (void)object; (void)info;
    g_paste_key_valid = false;
}

extern void mw_update_start(void);
extern bool mw_find_caret(pid_t front, CGRect *out);
extern void mw_caret_prepare(void);
extern void mw_caret_undo(void);
static void ensure_hud_panel(void);
void mw_host_rehearse_if_fake(void);

// The last call: the microphone and the engine stop.
void mw_stop(void) {
    mw_transcribe_shutdown();
    mw_audio_shutdown();
}

// The updater has put the new version in place.
void mw_quit_soon(void) { post_utf8(EV_QUIT, NULL, 0, 0); }

// Call once, on the main thread, before anything else.
void mw_start(void) {
    if (g_host) return;
    [NSApplication sharedApplication];
    NSApp.activationPolicy = NSApplicationActivationPolicyAccessory;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ mw_sparks_prepare(); });
    g_host = [MWHost new];

    [NSApp finishLaunching];
    mw_update_start();

    EventTypeSpec types[] = {{kEventClassKeyboard, kEventHotKeyPressed}, {kEventClassKeyboard, kEventHotKeyReleased}};
    InstallEventHandler(GetEventDispatcherTarget(), on_hotkey, 2, types, NULL, NULL);
    CFNotificationCenterAddObserver(CFNotificationCenterGetDistributedCenter(), NULL, on_input_source_changed,
                                    kTISNotifySelectedKeyboardInputSourceChanged, NULL, CFNotificationSuspensionBehaviorDeliverImmediately);

    // Pre-warm the hidden HUD panel so the first hotkey press never pays NSPanel/NSVisualEffectView setup.
    ensure_hud_panel();
    // Initialize speech engine queue and audio/device subsystem off the hotkey path.
    mw_transcribe_init();
    mw_audio_init();
    // Tests of the download: there is no model to wait for.
    if (getenv("MACWISPR_MODEL_MIRROR")) mw_host_rehearse_if_fake();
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

// One dictation of 3.7 s without a key press, or the events of MACWISPR_FAKE_KEYS: "1@0 2@3.7 5@8" is
// the shortcut down, up after 3.7 s, and quit after 8 s. "14:45@1" is a click on 45, "15:1033:60@1" the value 60 for 1033.
void mw_host_rehearse_if_fake(void) {
    static bool done;
    if (!fake_mic() || done) return;
    done = true;
    NSString *keys = NSProcessInfo.processInfo.environment[@"MACWISPR_FAKE_KEYS"] ?: @"1@0 2@3.7 5@8";
    for (NSString *key in [keys componentsSeparatedByString:@" "]) {
        NSArray<NSString *> *part = [key componentsSeparatedByString:@"@"];
        if (part.count != 2) continue;
        NSArray<NSString *> *what = [part[0] componentsSeparatedByString:@":"];
        uint32_t kind = (uint32_t)what[0].integerValue;
        double value = what.count > 1 ? what[1].doubleValue : 0;
        NSString *text = what.count > 2 ? what[2] : nil;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(part[1].doubleValue * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ mw_post(kind, text, value); });
    }
}

// Audio capture, device management, and speech engine live in audio.m and transcribe.m.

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

// Looks for the cursor in the app in front and answers with a caret event: "x y w h", or nothing.
void mw_caret(void) {
    NSString *fake = NSProcessInfo.processInfo.environment[@"MACWISPR_FAKE_CARET"];
    if (fake_mic()) { mw_post(EV_CARET, fake, 0); return; }
    pid_t front = NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        CGRect r;
        bool ok = mw_find_caret(front, &r);
        mw_post(EV_CARET, ok ? [NSString stringWithFormat:@"%f %f %f %f", r.origin.x, r.origin.y, r.size.width, r.size.height] : @"", 0);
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
- (NSRect)constrainFrameRect:(NSRect)rect toScreen:(NSScreen *)screen { (void)screen; return rect; }
@end

static MWPanel *g_panel;
static NSView *g_view;
static NSVisualEffectView *g_glass;
static CADisplayLink *g_link;
static int g_hud_island = -1;
static double g_hud_radius = -1.0;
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

static void ensure_hud_panel(void) {
    if (g_panel) return;
    g_dark_appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    g_panel = (MWPanel *)mw_clear_panel();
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
    if (!NSEqualRects(g_panel.frame, to)) {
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
