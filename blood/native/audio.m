// Audio capture, release-tail draining, bounded SampleRing, and Core Audio input device choice.
// Never touches ~/Library/Application Support/MacWispr or opens the real mic under MACWISPR_FAKE_MIC.
#import <AVFoundation/AVFoundation.h>
#import <Accelerate/Accelerate.h>
#import <AudioToolbox/AudioToolbox.h>
#import <Carbon/Carbon.h>
#import <CoreAudio/CoreAudio.h>
#import <Foundation/Foundation.h>
#include "audio.h"
#include "transcribe.h"
#include <math.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

static NSString *const kInputDeviceUIDKey = @"inputDeviceUID";

static NSString *fake_mic_path(void) {
    return NSProcessInfo.processInfo.environment[@"MACWISPR_FAKE_MIC"];
}

static int64_t copy_nsstring_utf8(NSString *s, uint8_t *out, uint64_t cap) {
    if (!s || !out || cap == 0) return 0;
    NSUInteger used = 0;
    [s getBytes:out maxLength:(NSUInteger)cap usedLength:&used
       encoding:NSUTF8StringEncoding options:0
          range:NSMakeRange(0, s.length) remainingRange:NULL];
    return (int64_t)used;
}

// =============================================================================
// 1. Pure Logic: Adaptive Release Tail + Device Resolution
// =============================================================================

void mw_tail_init(MWTailState *st, double hw_drain_ms, float noise_floor_rms, bool quiet_at_release) {
    memset(st, 0, sizeof(*st));
    if (hw_drain_ms < 0.0) hw_drain_ms = 0.0;
    if (hw_drain_ms > 45.0) hw_drain_ms = 45.0;
    st->hw_drain_ms = hw_drain_ms;
    st->hard_cap_ms = (double)MW_TAIL_HARD_CAP_MS;
    st->quiet_hold_ms = (double)MW_TAIL_QUIET_HOLD_MS;

    float nf = noise_floor_rms;
    if (!isfinite(nf) || nf < 0.001f) nf = 0.001f;
    if (nf > 0.015f) nf = 0.015f;
    float thr = nf * 2.5f;
    if (thr < 0.008f) thr = 0.008f;
    if (thr > 0.025f) thr = 0.025f;
    st->quiet_thresh = thr;
    st->quiet_at_release = quiet_at_release;
    // If already quiet before release, seed quiet_run_ms so we stop immediately once
    // the hardware-in-flight buffer lands and confirms quietness.
    st->quiet_run_ms = quiet_at_release ? st->quiet_hold_ms : 0.0;
}

bool mw_tail_feed(MWTailState *st, const float *samples, size_t count) {
    if (!st) return true;
    if (count > 0 && samples) {
        st->got_post_release_buf = true;
        // Inspect in 10 ms (160-sample) slices so a 20–30 ms tap buffer catches
        // end-of-word dropoff with 10 ms granularity.
        const size_t step = MW_SAMPLE_RATE / 100; // 160 samples = 10 ms
        size_t at = 0;
        while (at < count) {
            size_t n = count - at;
            if (n > step) n = step;
            float rms = 0.0f;
            vDSP_rmsqv(samples + at, 1, &rms, (vDSP_Length)n);
            double dt_ms = (double)n * 1000.0 / (double)MW_SAMPLE_RATE;
            st->elapsed_ms += dt_ms;
            if (rms < st->quiet_thresh) {
                st->quiet_run_ms += dt_ms;
            } else {
                st->quiet_run_ms = 0.0;
                st->quiet_at_release = false;
            }
            at += n;
        }
    }
    if (st->elapsed_ms >= st->hard_cap_ms) return true;
    // Always wait until the hardware buffer already in flight at release has landed.
    if (st->elapsed_ms < st->hw_drain_ms) return false;
    if (st->hw_drain_ms > 0.0 && !st->got_post_release_buf) return false;
    // Stop early once we have continuous quiet confirmation.
    return st->quiet_run_ms >= st->quiet_hold_ms;
}

uint32_t mw_resolve_input_device(const char *requested_uid,
                                 const MWDeviceEntry *available,
                                 size_t available_count,
                                 uint32_t default_device_id) {
    if (requested_uid) {
        // Trim ASCII whitespace/newlines (matches Swift InputDeviceResolver).
        const char *s = requested_uid;
        while (*s == ' ' || *s == '\t' || *s == '\r' || *s == '\n') s++;
        size_t len = strlen(s);
        while (len > 0 && (s[len - 1] == ' ' || s[len - 1] == '\t' || s[len - 1] == '\r' || s[len - 1] == '\n')) len--;
        if (len > 0 && available) {
            for (size_t i = 0; i < available_count; i++) {
                if (available[i].uid && strlen(available[i].uid) == len &&
                    memcmp(available[i].uid, s, len) == 0) {
                    return available[i].device_id;
                }
            }
        }
    }
    return default_device_id;
}

// =============================================================================
// 2. Bounded SampleRing (RAM tail + unlinked PCM16 temp spill file)
// =============================================================================

struct MWSampleRing {
    _Atomic int refcount;
    os_unfair_lock lock;
    size_t ram_cap;
    size_t keep_tail;
    float *ram;
    size_t ram_len;
    size_t ram_alloc;
    size_t ram_start;       // absolute sample index of ram[0] (samples already spilled)
    size_t total_count;
    int spill_fd;           // unlinked temp file holding int16 PCM16 samples [0 .. ram_start)
    bool spill_scheduled;
    bool closed;
    dispatch_queue_t spill_q;
};

static dispatch_queue_t ring_spill_queue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
        q = dispatch_queue_create("macwispr.samplering.spill", attr);
    });
    return q;
}

static void ring_destroy(MWSampleRing *r) {
    if (!r) return;
    if (r->spill_fd >= 0) close(r->spill_fd);
    free(r->ram);
    free(r);
}

MWSampleRing *mw_ring_create(size_t ram_cap_samples, size_t keep_tail_samples) {
    if (ram_cap_samples < MW_SAMPLE_RATE) ram_cap_samples = MW_SAMPLE_RATE;
    if (keep_tail_samples < MW_SAMPLE_RATE / 4) keep_tail_samples = MW_SAMPLE_RATE / 4;
    if (keep_tail_samples > ram_cap_samples) keep_tail_samples = ram_cap_samples;

    MWSampleRing *r = calloc(1, sizeof(*r));
    if (!r) return NULL;
    atomic_init(&r->refcount, 1);
    r->lock = OS_UNFAIR_LOCK_INIT;
    r->ram_cap = ram_cap_samples;
    r->keep_tail = keep_tail_samples;
    r->spill_fd = -1;
    r->spill_q = ring_spill_queue();
    size_t init_cap = MW_SAMPLE_RATE * 8;
    if (init_cap > ram_cap_samples) init_cap = ram_cap_samples;
    r->ram = malloc(init_cap * sizeof(float));
    if (!r->ram) { free(r); return NULL; }
    r->ram_alloc = init_cap;
    return r;
}

void mw_ring_retain(MWSampleRing *ring) {
    if (ring) atomic_fetch_add_explicit(&ring->refcount, 1, memory_order_relaxed);
}

void mw_ring_release(MWSampleRing *ring) {
    if (!ring) return;
    if (atomic_fetch_sub_explicit(&ring->refcount, 1, memory_order_acq_rel) == 1) {
        ring_destroy(ring);
    }
}

static int ring_ensure_spill_fd_locked_out(MWSampleRing *r) {
    os_unfair_lock_lock(&r->lock);
    int fd = r->spill_fd;
    os_unfair_lock_unlock(&r->lock);
    if (fd >= 0) return fd;

    NSString *tmp = NSTemporaryDirectory();
    char path[1024];
    int n = snprintf(path, sizeof(path), "%smacwispr-ring-XXXXXX", tmp.fileSystemRepresentation ?: "/tmp/");
    if (n <= 0 || (size_t)n >= sizeof(path)) return -1;
    fd = mkstemp(path);
    if (fd < 0) return -1;
    // Unlink immediately: disk space is guaranteed reclaimed on close or crash.
    unlink(path);

    os_unfair_lock_lock(&r->lock);
    if (r->spill_fd < 0) {
        r->spill_fd = fd;
    } else {
        close(fd);
        fd = r->spill_fd;
    }
    os_unfair_lock_unlock(&r->lock);
    return fd;
}

static void ring_spill_if_needed(MWSampleRing *r) {
    os_unfair_lock_lock(&r->lock);
    r->spill_scheduled = false;
    if (r->closed || r->ram_len <= r->ram_cap || r->ram_len <= r->keep_tail) {
        os_unfair_lock_unlock(&r->lock);
        mw_ring_release(r);
        return;
    }
    size_t extra = r->ram_len - r->keep_tail;
    size_t write_offset_samples = r->ram_start;
    float *copy = malloc(extra * sizeof(float));
    if (copy) memcpy(copy, r->ram, extra * sizeof(float));
    os_unfair_lock_unlock(&r->lock);

    if (!copy) { mw_ring_release(r); return; }

    int fd = ring_ensure_spill_fd_locked_out(r);
    bool wrote_ok = false;
    if (fd >= 0) {
        // Convert float32 [-1, 1] -> int16 PCM16 using Accelerate (matches PCMCodec.swift).
        float scale = 32767.0f, lo = -32768.0f, hi = 32767.0f;
        vDSP_vsmul(copy, 1, &scale, copy, 1, (vDSP_Length)extra);
        vDSP_vclip(copy, 1, &lo, &hi, copy, 1, (vDSP_Length)extra);
        int16_t *pcm16 = malloc(extra * sizeof(int16_t));
        if (pcm16) {
            vDSP_vfixr16(copy, 1, pcm16, 1, (vDSP_Length)extra);
            const uint8_t *p = (const uint8_t *)pcm16;
            size_t left = extra * sizeof(int16_t);
            off_t off = (off_t)(write_offset_samples * sizeof(int16_t));
            wrote_ok = true;
            while (left > 0) {
                ssize_t w = pwrite(fd, p, left, off);
                if (w <= 0) { wrote_ok = false; break; }
                p += w;
                off += w;
                left -= (size_t)w;
            }
            free(pcm16);
        }
    }
    free(copy);

    if (wrote_ok) {
        os_unfair_lock_lock(&r->lock);
        if (!r->closed && r->ram_start == write_offset_samples && r->ram_len >= extra) {
            size_t rem = r->ram_len - extra;
            if (rem > 0) memmove(r->ram, r->ram + extra, rem * sizeof(float));
            r->ram_len = rem;
            r->ram_start += extra;
        }
        os_unfair_lock_unlock(&r->lock);
    }
    mw_ring_release(r);
}

void mw_ring_append(MWSampleRing *r, const float *samples, size_t count) {
    if (!r || !samples || count == 0) return;
    bool schedule_spill = false;
    os_unfair_lock_lock(&r->lock);
    if (r->closed) {
        os_unfair_lock_unlock(&r->lock);
        return;
    }
    if (r->ram_len + count > r->ram_alloc) {
        size_t next = r->ram_alloc ? r->ram_alloc * 2 : (MW_SAMPLE_RATE * 8);
        while (next < r->ram_len + count) next *= 2;
        float *grown = realloc(r->ram, next * sizeof(float));
        if (!grown) {
            os_unfair_lock_unlock(&r->lock);
            return;
        }
        r->ram = grown;
        r->ram_alloc = next;
    }
    memcpy(r->ram + r->ram_len, samples, count * sizeof(float));
    r->ram_len += count;
    r->total_count += count;
    if (r->ram_len > r->ram_cap && !r->spill_scheduled) {
        r->spill_scheduled = true;
        schedule_spill = true;
        mw_ring_retain(r);
    }
    os_unfair_lock_unlock(&r->lock);

    if (schedule_spill) {
        dispatch_async(r->spill_q, ^{ ring_spill_if_needed(r); });
    }
}

size_t mw_ring_count(MWSampleRing *r) {
    if (!r) return 0;
    os_unfair_lock_lock(&r->lock);
    size_t n = r->total_count;
    os_unfair_lock_unlock(&r->lock);
    return n;
}

size_t mw_ring_read_range(MWSampleRing *r, size_t start, size_t count, float *dst) {
    if (!r || !dst || count == 0) return 0;
    os_unfair_lock_lock(&r->lock);
    if (start >= r->total_count) {
        os_unfair_lock_unlock(&r->lock);
        return 0;
    }
    size_t end = start + count;
    if (end > r->total_count) end = r->total_count;
    size_t ram_start = r->ram_start;
    int fd = r->spill_fd;

    // Copy RAM portion directly under lock so spill can never race our slice.
    size_t ram_from = start > ram_start ? start : ram_start;
    size_t ram_n = 0;
    if (end > ram_from) {
        size_t local = ram_from - ram_start;
        if (local < r->ram_len) {
            ram_n = end - ram_from;
            if (local + ram_n > r->ram_len) ram_n = r->ram_len - local;
            memcpy(dst + (ram_from - start), r->ram + local, ram_n * sizeof(float));
        }
    }
    os_unfair_lock_unlock(&r->lock);

    // Read spilled prefix [start .. min(end, ram_start)) via pread (thread-safe, no seek).
    size_t spill_end = end < ram_start ? end : ram_start;
    size_t spill_n = spill_end > start ? (spill_end - start) : 0;
    if (spill_n > 0) {
        if (fd >= 0) {
            int16_t *pcm16 = malloc(spill_n * sizeof(int16_t));
            if (pcm16) {
                uint8_t *p = (uint8_t *)pcm16;
                size_t want = spill_n * sizeof(int16_t), got = 0;
                off_t off = (off_t)(start * sizeof(int16_t));
                while (got < want) {
                    ssize_t rd = pread(fd, p + got, want - got, off + (off_t)got);
                    if (rd <= 0) break;
                    got += (size_t)rd;
                }
                size_t got_samples = got / sizeof(int16_t);
                if (got_samples > 0) {
                    vDSP_vflt16(pcm16, 1, dst, 1, (vDSP_Length)got_samples);
                    float inv = 1.0f / 32767.0f;
                    vDSP_vsmul(dst, 1, &inv, dst, 1, (vDSP_Length)got_samples);
                }
                if (got_samples < spill_n) {
                    memset(dst + got_samples, 0, (spill_n - got_samples) * sizeof(float));
                }
                free(pcm16);
            } else {
                memset(dst, 0, spill_n * sizeof(float));
            }
        } else {
            memset(dst, 0, spill_n * sizeof(float));
        }
    }
    return spill_n + ram_n;
}

float *mw_ring_snapshot_tail(MWSampleRing *r, size_t max_samples, size_t *out_count) {
    if (out_count) *out_count = 0;
    if (!r || max_samples == 0) return NULL;
    size_t total = mw_ring_count(r);
    if (total == 0) return NULL;
    size_t n = total < max_samples ? total : max_samples;
    float *buf = malloc(n * sizeof(float));
    if (!buf) return NULL;
    size_t got = mw_ring_read_range(r, total - n, n, buf);
    if (out_count) *out_count = got;
    if (got == 0) { free(buf); return NULL; }
    return buf;
}

// =============================================================================
// 3. Core Audio Input Device Enumeration, Resolution & Change Listener
// =============================================================================

@interface MWDeviceInfo : NSObject
@property (nonatomic, copy) NSString *uid;
@property (nonatomic, copy) NSString *name;
@property (nonatomic) AudioDeviceID deviceID;
@end
@implementation MWDeviceInfo
@end

static NSString *ca_read_string(AudioDeviceID dev, AudioObjectPropertySelector sel) {
    AudioObjectPropertyAddress addr = {sel, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    CFStringRef ref = NULL;
    UInt32 size = sizeof(ref);
    if (AudioObjectGetPropertyData(dev, &addr, 0, NULL, &size, &ref) != noErr || !ref) return nil;
    return (NSString *)CFBridgingRelease(ref);
}

static bool ca_device_has_input(AudioDeviceID dev) {
    AudioObjectPropertyAddress addr = {
        kAudioDevicePropertyStreamConfiguration,
        kAudioDevicePropertyScopeInput,
        kAudioObjectPropertyElementMain
    };
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(dev, &addr, 0, NULL, &size) != noErr || size == 0) return false;
    AudioBufferList *abl = malloc(size);
    if (!abl) return false;
    bool has = false;
    if (AudioObjectGetPropertyData(dev, &addr, 0, NULL, &size, abl) == noErr) {
        for (UInt32 i = 0; i < abl->mNumberBuffers; i++) {
            if (abl->mBuffers[i].mNumberChannels > 0) { has = true; break; }
        }
    }
    free(abl);
    return has;
}

static bool ca_device_is_alive(AudioDeviceID dev) {
    AudioObjectPropertyAddress addr = {
        kAudioDevicePropertyDeviceIsAlive,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    UInt32 alive = 0, size = sizeof(alive);
    if (AudioObjectGetPropertyData(dev, &addr, 0, NULL, &size, &alive) != noErr) return true;
    return alive != 0;
}

static MWDeviceInfo *ca_device_info(AudioDeviceID dev) {
    if (dev == 0 || !ca_device_has_input(dev) || !ca_device_is_alive(dev)) return nil;
    NSString *uid = ca_read_string(dev, kAudioDevicePropertyDeviceUID);
    if (!uid.length) return nil;
    NSString *name = ca_read_string(dev, kAudioDevicePropertyDeviceNameCFString)
                  ?: ca_read_string(dev, kAudioObjectPropertyName);
    if (!name.length) return nil;
    MWDeviceInfo *info = [MWDeviceInfo new];
    info.uid = uid;
    info.name = name;
    info.deviceID = dev;
    return info;
}

static AudioDeviceID ca_default_input_id(void) {
    AudioObjectPropertyAddress addr = {
        kAudioHardwarePropertyDefaultInputDevice,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    AudioDeviceID dev = 0;
    UInt32 size = sizeof(dev);
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, &size, &dev) != noErr) return 0;
    return dev;
}

static NSArray<MWDeviceInfo *> *ca_input_devices(void) {
    AudioObjectPropertyAddress addr = {
        kAudioHardwarePropertyDevices,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &addr, 0, NULL, &size) != noErr || size == 0)
        return @[];
    size_t count = size / sizeof(AudioDeviceID);
    AudioDeviceID *ids = malloc(size);
    if (!ids) return @[];
    NSMutableArray<MWDeviceInfo *> *list = [NSMutableArray arrayWithCapacity:count];
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, &size, ids) == noErr) {
        size_t n = size / sizeof(AudioDeviceID);
        for (size_t i = 0; i < n; i++) {
            MWDeviceInfo *info = ca_device_info(ids[i]);
            if (info) [list addObject:info];
        }
    }
    free(ids);
    [list sortUsingComparator:^NSComparisonResult(MWDeviceInfo *a, MWDeviceInfo *b) {
        return [a.name localizedCaseInsensitiveCompare:b.name];
    }];
    return list;
}

static AudioDeviceID ca_resolve_saved_device(NSString *requestedUID) {
    NSArray<MWDeviceInfo *> *devices = ca_input_devices();
    AudioDeviceID defID = ca_default_input_id();
    size_t n = devices.count;
    MWDeviceEntry *entries = n ? calloc(n, sizeof(MWDeviceEntry)) : NULL;
    for (size_t i = 0; i < n && entries; i++) {
        entries[i].uid = devices[i].uid.UTF8String;
        entries[i].device_id = devices[i].deviceID;
    }
    AudioDeviceID chosen = mw_resolve_input_device(requestedUID.UTF8String, entries, n, defID);
    free(entries);
    return chosen;
}

// Queries hardware input buffer + latency + safety offset in milliseconds (clamped [15, 40]).
static double ca_input_drain_ms(AudioDeviceID dev) {
    if (dev == 0) return 20.0;
    Float64 sr = 48000.0;
    UInt32 sz = sizeof(sr);
    AudioObjectPropertyAddress srAddr = {kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    if (AudioObjectGetPropertyData(dev, &srAddr, 0, NULL, &sz, &sr) != noErr || sr <= 0) sr = 48000.0;

    UInt32 bufFrames = 512, latency = 0, safety = 0;
    sz = sizeof(bufFrames);
    AudioObjectPropertyAddress bfAddr = {kAudioDevicePropertyBufferFrameSize, kAudioDevicePropertyScopeInput, kAudioObjectPropertyElementMain};
    if (AudioObjectGetPropertyData(dev, &bfAddr, 0, NULL, &sz, &bufFrames) != noErr) {
        bfAddr.mScope = kAudioObjectPropertyScopeGlobal;
        AudioObjectGetPropertyData(dev, &bfAddr, 0, NULL, &sz, &bufFrames);
    }
    sz = sizeof(latency);
    AudioObjectPropertyAddress latAddr = {kAudioDevicePropertyLatency, kAudioDevicePropertyScopeInput, kAudioObjectPropertyElementMain};
    AudioObjectGetPropertyData(dev, &latAddr, 0, NULL, &sz, &latency);
    sz = sizeof(safety);
    AudioObjectPropertyAddress safAddr = {kAudioDevicePropertySafetyOffset, kAudioDevicePropertyScopeInput, kAudioObjectPropertyElementMain};
    AudioObjectGetPropertyData(dev, &safAddr, 0, NULL, &sz, &safety);

    double ms = (double)(bufFrames + latency + safety) * 1000.0 / sr;
    if (ms < 15.0) ms = 15.0;
    if (ms > 40.0) ms = 40.0;
    return ms;
}

static NSString *sanitize_field(NSString *s) {
    if (!s.length) return @"";
    NSString *clean = [s stringByReplacingOccurrencesOfString:@"\t" withString:@" "];
    clean = [clean stringByReplacingOccurrencesOfString:@"\r" withString:@" "];
    clean = [clean stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
    return clean;
}

int64_t mw_input_devices(uint8_t *out, uint64_t cap) {
    @autoreleasepool {
        NSArray<MWDeviceInfo *> *devices = ca_input_devices();
        if (devices.count == 0) return 0;
        NSMutableString *buf = [NSMutableString new];
        for (NSUInteger i = 0; i < devices.count; i++) {
            if (i > 0) [buf appendString:@"\n"];
            [buf appendFormat:@"%@\t%@", sanitize_field(devices[i].uid), sanitize_field(devices[i].name)];
        }
        return copy_nsstring_utf8(buf, out, cap);
    }
}

int64_t mw_default_input_name(uint8_t *out, uint64_t cap) {
    @autoreleasepool {
        AudioDeviceID defID = ca_default_input_id();
        MWDeviceInfo *info = defID ? ca_device_info(defID) : nil;
        NSString *name = info ? sanitize_field(info.name) : @"System Default";
        return copy_nsstring_utf8(name, out, cap);
    }
}

// =============================================================================
// 4. Audio Capture Session State & Off-Main-Thread Engine / Tail Controller
// =============================================================================

typedef enum {
    CAP_IDLE = 0,
    CAP_RECORDING = 1,
    CAP_TAILING = 2,
} CaptureState;

static dispatch_queue_t g_audio_q; // serial QOS_CLASS_USER_INTERACTIVE: owns all capture state
static os_unfair_lock g_session_lock = OS_UNFAIR_LOCK_INIT;
static MWSampleRing *g_live_ring; // retained; read by mw_partial() & audio tap
static uint64_t g_live_take;      // take id owning g_live_ring

static _Atomic uint64_t g_next_take;
static _Atomic uint64_t g_cancelled_up_to; // any take <= this was cancelled via mw_record_cancel()
static _Atomic bool g_is_recording;   // true while key held / actively recording (false during tail)
static _Atomic bool g_capturing;      // true during recording AND release tail (blocks bg meeting jobs)
static _Atomic bool g_meter_active;   // false immediately on release so mw_level() drops to 0 at once
static _Atomic float g_level;
static _Atomic bool g_shutting_down;

// State touched ONLY on g_audio_q:
static CaptureState g_cap_state = CAP_IDLE;
static uint64_t g_cap_take;
static MWSampleRing *g_cap_ring;      // retained for g_cap_take
static MWTailState g_tail;
static uint64_t g_tail_start_ns;
static dispatch_source_t g_tail_timer;
static float g_noise_floor = 0.004f;
static double g_quiet_before_release_ms;
static double g_current_drain_ms = 20.0;
static int g_config_restarts;

static AVAudioEngine *g_audio;
static AVAudioConverter *g_converter;
static AVAudioPCMBuffer *g_conv_out;
static bool g_audio_tapped;
static AudioDeviceID g_bound_device;
static NSString *g_saved_uid; // cached from NSUserDefaults (updated on set/change/start)

static dispatch_source_t g_fake_timer;
static float *g_fake_pcm;
static size_t g_fake_len;
static NSString *g_fake_path;

// Escape cancel shortcut lives in host.m; forward hooks keep hotkey code in host.m.
extern void mw_host_arm_cancel_key(bool arm);

static void stop_tail_timer_on_audio_q(void) {
    if (g_tail_timer) {
        dispatch_source_cancel(g_tail_timer);
        g_tail_timer = nil;
    }
}

static void stop_fake_timer_on_audio_q(void) {
    if (g_fake_timer) {
        dispatch_source_cancel(g_fake_timer);
        g_fake_timer = nil;
    }
}

static void stop_hardware_on_audio_q(void) {
    stop_fake_timer_on_audio_q();
    if (g_audio && g_audio.running) {
        [g_audio stop];
        [g_converter reset];
    }
}

static void clear_live_ring_if_take(uint64_t take) {
    os_unfair_lock_lock(&g_session_lock);
    if (g_live_take == take && g_live_ring) {
        MWSampleRing *old = g_live_ring;
        g_live_ring = NULL;
        g_live_take = 0;
        os_unfair_lock_unlock(&g_session_lock);
        mw_ring_release(old);
        return;
    }
    os_unfair_lock_unlock(&g_session_lock);
}

// Finishes a stopping/tailing take on g_audio_q: hands its owned MWSampleRing to the
// transcription engine (if !cancelled) and optionally stops the audio hardware.
static void finish_capture_on_audio_q(bool submit_final, bool stop_hw) {
    stop_tail_timer_on_audio_q();
    uint64_t take = g_cap_take;
    MWSampleRing *ring = g_cap_ring;
    g_cap_ring = NULL;
    g_cap_take = 0;
    g_cap_state = CAP_IDLE;
    clear_live_ring_if_take(take);
    if (stop_hw) stop_hardware_on_audio_q();

    if (ring) {
        if (submit_final && !atomic_load(&g_shutting_down)) {
            // Transfers `ring` ownership to transcribe.m (increments dictation priority BEFORE clearing g_capturing).
            mw_transcribe_final_ring(ring, take);
            atomic_store_explicit(&g_capturing, false, memory_order_release);
        } else {
            mw_ring_release(ring);
            atomic_store_explicit(&g_capturing, false, memory_order_release);
            mw_transcribe_wake_bg();
        }
    } else {
        atomic_store_explicit(&g_capturing, false, memory_order_release);
        mw_transcribe_wake_bg();
    }
}

static void arm_tail_timer_on_audio_q(uint64_t take, int64_t delay_ms) {
    stop_tail_timer_on_audio_q();
    if (delay_ms < 1) delay_ms = 1;
    dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, g_audio_q);
    dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, delay_ms * NSEC_PER_MSEC),
                              DISPATCH_TIME_FOREVER, 2 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(t, ^{
        if (g_cap_state == CAP_TAILING && g_cap_take == take) {
            finish_capture_on_audio_q(true, true);
        }
    });
    g_tail_timer = t;
    dispatch_resume(t);
}

// Called from the audio tap (real-time thread) or fake-mic timer (g_audio_q) with 16 kHz mono float32.
static void audio_ingest_samples(MWSampleRing *target_ring, uint64_t take, const float *x, size_t n) {
    if (!target_ring || !x || n == 0) return;

    float rms = 0.0f;
    vDSP_rmsqv(x, 1, &rms, (vDSP_Length)n);
    if (atomic_load_explicit(&g_meter_active, memory_order_relaxed)) {
        atomic_store_explicit(&g_level, rms, memory_order_relaxed);
    }

    mw_ring_append(target_ring, x, n);

    // Track quietness & evaluate tail completion on g_audio_q (serialized, zero lock contention on RT thread).
    bool in_tail = !atomic_load_explicit(&g_is_recording, memory_order_acquire);
    if (in_tail) {
        float *copy = malloc(n * sizeof(float));
        if (copy) {
            memcpy(copy, x, n * sizeof(float));
            dispatch_async(g_audio_q, ^{
                if (g_cap_state == CAP_TAILING && g_cap_take == take) {
                    bool was_quiet = g_tail.quiet_at_release;
                    if (mw_tail_feed(&g_tail, copy, n)) {
                        finish_capture_on_audio_q(true, true);
                    } else if (was_quiet && !g_tail.quiet_at_release) {
                        // Speech appeared inside the in-flight hardware buffer: extend deadline to hard cap.
                        uint64_t elapsed_ms = (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - g_tail_start_ns) / 1000000ULL;
                        int64_t rem = (int64_t)MW_TAIL_HARD_CAP_MS - (int64_t)elapsed_ms;
                        if (rem <= 0) finish_capture_on_audio_q(true, true);
                        else arm_tail_timer_on_audio_q(take, rem);
                    }
                }
                free(copy);
            });
        }
    } else {
        double dt_ms = (double)n * 1000.0 / (double)MW_SAMPLE_RATE;
        dispatch_async(g_audio_q, ^{
            if (g_cap_state != CAP_RECORDING || g_cap_take != take) return;
            // Adaptive noise floor (slow downward / very slow upward tracking on quiet segments).
            if (rms > 0.0002f && rms < g_noise_floor) {
                g_noise_floor = g_noise_floor * 0.85f + rms * 0.15f;
            } else if (rms < 0.015f) {
                g_noise_floor = g_noise_floor * 0.99f + rms * 0.01f;
            }
            float thr = fmaxf(0.008f, fminf(0.025f, g_noise_floor * 2.5f));
            if (rms < thr) g_quiet_before_release_ms += dt_ms;
            else g_quiet_before_release_ms = 0.0;
        });
    }
}

// ---- Fake mic (tests; never touches real microphone) -------------------------

static bool ensure_fake_wav_loaded_on_audio_q(NSString *path) {
    if (g_fake_pcm && g_fake_path && [g_fake_path isEqualToString:path]) return true;
    NSError *error = nil;
    AVAudioFile *file = [[AVAudioFile alloc] initForReading:[NSURL fileURLWithPath:path] error:&error];
    if (!file || file.processingFormat.sampleRate != MW_SAMPLE_RATE) return false;
    AVAudioPCMBuffer *all = [[AVAudioPCMBuffer alloc] initWithPCMFormat:file.processingFormat
                                                          frameCapacity:(AVAudioFrameCount)file.length];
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

static void start_fake_mic_on_audio_q(NSString *path, uint64_t take, MWSampleRing *ring) {
    stop_fake_timer_on_audio_q();
    if (!ensure_fake_wav_loaded_on_audio_q(path)) {
        if (g_cap_take == take) {
            atomic_store(&g_is_recording, false);
            atomic_store(&g_meter_active, false);
            finish_capture_on_audio_q(false, false);
            mw_host_post_utf8(MW_EV_MIC_FAILED, "unavailable", 11, 0);
        }
        return;
    }
    g_current_drain_ms = 20.0;
    const size_t chunk = MW_SAMPLE_RATE / 50; // 20 ms
    __block size_t at = 0;

    // Immediate first 20 ms chunk at t=0 (zero lost first syllable).
    if (g_cap_state == CAP_RECORDING && g_cap_take == take && g_fake_len > 0) {
        size_t n = g_fake_len < chunk ? g_fake_len : chunk;
        audio_ingest_samples(ring, take, g_fake_pcm, n);
        at = n;
    }
    mw_ring_retain(ring);
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, g_audio_q);
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_MSEC),
                              20 * NSEC_PER_MSEC, 1 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(timer, ^{
        if ((g_cap_state != CAP_RECORDING && g_cap_state != CAP_TAILING) || g_cap_take != take) {
            stop_fake_timer_on_audio_q();
            return;
        }
        if (at >= g_fake_len) {
            // End of fake WAV: if tailing, finish immediately; otherwise emit silence.
            if (g_cap_state == CAP_TAILING) {
                finish_capture_on_audio_q(true, true);
            } else {
                stop_fake_timer_on_audio_q();
            }
            return;
        }
        size_t rem = g_fake_len - at;
        size_t n = rem < chunk ? rem : chunk;
        audio_ingest_samples(ring, take, g_fake_pcm + at, n);
        at += n;
    });
    dispatch_source_set_cancel_handler(timer, ^{ mw_ring_release(ring); });
    g_fake_timer = timer;
    dispatch_resume(timer);
}

// ---- Real microphone (AVAudioEngine + Core Audio device binding) -------------

static void teardown_real_audio_on_audio_q(void) {
    if (!g_audio) return;
    if (g_audio_tapped) {
        [g_audio.inputNode removeTapOnBus:0];
        g_audio_tapped = false;
    }
    if (g_audio.running) [g_audio stop];
    [g_audio reset];
    g_converter = nil;
    g_conv_out = nil;
}

static bool bind_input_device_on_audio_q(AudioDeviceID target_dev) {
    if (!g_audio || target_dev == 0) return false;
    AudioUnit au = g_audio.inputNode.audioUnit;
    if (!au) return false;
    AudioDeviceID current = 0;
    UInt32 size = sizeof(current);
    if (AudioUnitGetProperty(au, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                             &current, &size) == noErr && current == target_dev) {
        g_bound_device = target_dev;
        return true;
    }
    AudioDeviceID dev = target_dev;
    OSStatus st = AudioUnitSetProperty(au, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                       &dev, sizeof(dev));
    if (st == noErr) {
        g_bound_device = target_dev;
        return true;
    }
    return false;
}

static NSString *read_saved_input_uid(void) {
    NSString *uid = [NSUserDefaults.standardUserDefaults stringForKey:kInputDeviceUIDKey];
    return uid ?: @"";
}

// Prepares AVAudioEngine for the currently resolved input device without starting I/O.
// Tap reads current (g_live_ring, g_live_take) under g_session_lock so a new take swaps
// cleanly into the running engine with zero mixed samples.
static bool prepare_real_audio_on_audio_q(bool force_rebind) {
    AudioDeviceID target_dev = ca_resolve_saved_device(g_saved_uid ?: read_saved_input_uid());
    if (g_audio && g_audio_tapped && !force_rebind && target_dev != 0 && target_dev == g_bound_device) {
        if (!g_audio.running) [g_audio prepare];
        return true;
    }
    if (!g_audio) {
        g_audio = [AVAudioEngine new];
        [[NSNotificationCenter defaultCenter] addObserverForName:AVAudioEngineConfigurationChangeNotification
                                                          object:g_audio queue:nil
                                                      usingBlock:^(NSNotification *n) {
            (void)n;
            dispatch_async(g_audio_q, ^{
                if (atomic_load(&g_shutting_down) || fake_mic_path()) return;
                if (g_cap_state == CAP_IDLE) {
                    // Dormant: rebuild cleanly for the new device/format so next hotkey stays instant.
                    teardown_real_audio_on_audio_q();
                    if ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] == AVAuthorizationStatusAuthorized) {
                        prepare_real_audio_on_audio_q(true);
                    }
                    return;
                }
                // Active recording or release tail: port CaptureConfigurationChange.
                if (g_config_restarts < MW_CONFIG_MAX_RESTARTS) {
                    g_config_restarts++;
                    teardown_real_audio_on_audio_q();
                    NSError *err = nil;
                    if (prepare_real_audio_on_audio_q(true) && [g_audio startAndReturnError:&err]) {
                        return;
                    }
                }
                // Too many restarts or device gone: if tailing, finish cleanly with what we have!
                if (g_cap_state == CAP_TAILING) {
                    finish_capture_on_audio_q(true, true);
                } else {
                    atomic_store(&g_is_recording, false);
                    atomic_store(&g_meter_active, false);
                    atomic_store(&g_level, 0);
                    dispatch_async(dispatch_get_main_queue(), ^{ mw_host_arm_cancel_key(false); });
                    finish_capture_on_audio_q(false, true);
                    mw_host_post_utf8(MW_EV_MIC_FAILED, "unavailable", 11, 0);
                }
            });
        }];
    } else {
        teardown_real_audio_on_audio_q();
    }

    if (target_dev != 0) bind_input_device_on_audio_q(target_dev);
    g_current_drain_ms = ca_input_drain_ms(target_dev);

    AVAudioInputNode *input = g_audio.inputNode;
    AVAudioFormat *from = [input outputFormatForBus:0];
    if (from.sampleRate <= 0 || from.channelCount == 0) return false;

    bool passthrough = (fabs(from.sampleRate - MW_SAMPLE_RATE) < 1.0 &&
                        from.channelCount == 1 &&
                        from.commonFormat == AVAudioPCMFormatFloat32);
    AVAudioConverter *conv = nil;
    AVAudioPCMBuffer *outBuf = nil;
    if (!passthrough) {
        AVAudioFormat *to = [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatFloat32
                                                             sampleRate:MW_SAMPLE_RATE channels:1 interleaved:NO];
        conv = [[AVAudioConverter alloc] initFromFormat:from toFormat:to];
        if (!conv) return false;
        double ratio = (double)MW_SAMPLE_RATE / from.sampleRate;
        AVAudioFrameCount cap = (AVAudioFrameCount)ceil(4096.0 * fmax(ratio, 1.0)) + 128;
        outBuf = [[AVAudioPCMBuffer alloc] initWithPCMFormat:to frameCapacity:cap];
        g_converter = conv;
        g_conv_out = outBuf;
    }

    [input installTapOnBus:0 bufferSize:256 format:from block:^(AVAudioPCMBuffer *buffer, AVAudioTime *when) {
        (void)when;
        if (buffer.frameLength == 0) return;

        // Snapshot current active (ring, take) atomically under tiny unfair lock.
        MWSampleRing *ring = NULL;
        uint64_t take = 0;
        os_unfair_lock_lock(&g_session_lock);
        if (g_live_ring) {
            ring = g_live_ring;
            take = g_live_take;
            mw_ring_retain(ring);
        }
        os_unfair_lock_unlock(&g_session_lock);
        if (!ring) return;

        if (passthrough) {
            if (buffer.floatChannelData) {
                audio_ingest_samples(ring, take, buffer.floatChannelData[0], buffer.frameLength);
            }
        } else {
            outBuf.frameLength = 0;
            __block bool given = false;
            NSError *error = nil;
            [conv convertToBuffer:outBuf error:&error
               withInputFromBlock:^AVAudioBuffer *(AVAudioPacketCount n, AVAudioConverterInputStatus *status) {
                (void)n;
                if (given) { *status = AVAudioConverterInputStatus_NoDataNow; return nil; }
                given = true;
                *status = AVAudioConverterInputStatus_HaveData;
                return buffer;
            }];
            if (!error && outBuf.frameLength > 0 && outBuf.floatChannelData) {
                audio_ingest_samples(ring, take, outBuf.floatChannelData[0], outBuf.frameLength);
            }
        }
        mw_ring_release(ring);
    }];
    g_audio_tapped = true;
    [g_audio prepare];
    return true;
}

static void start_real_mic_on_audio_q(uint64_t take) {
    if (g_cap_state != CAP_RECORDING || g_cap_take != take) return;
    g_saved_uid = read_saved_input_uid();
    if (!prepare_real_audio_on_audio_q(false)) {
        atomic_store(&g_is_recording, false);
        atomic_store(&g_meter_active, false);
        dispatch_async(dispatch_get_main_queue(), ^{ mw_host_arm_cancel_key(false); });
        finish_capture_on_audio_q(false, false);
        mw_host_post_utf8(MW_EV_MIC_FAILED, "unavailable", 11, 0);
        return;
    }
    NSError *error = nil;
    if (!g_audio.running && ![g_audio startAndReturnError:&error]) {
        teardown_real_audio_on_audio_q();
        if (!prepare_real_audio_on_audio_q(true) || ![g_audio startAndReturnError:&error]) {
            atomic_store(&g_is_recording, false);
            atomic_store(&g_meter_active, false);
            dispatch_async(dispatch_get_main_queue(), ^{ mw_host_arm_cancel_key(false); });
            finish_capture_on_audio_q(false, false);
            mw_host_post_utf8(MW_EV_MIC_FAILED, "unavailable", 11, 0);
        }
    }
}

static void handle_device_list_or_default_changed_on_audio_q(void) {
    if (atomic_load(&g_shutting_down)) return;
    mw_host_post_utf8(MW_EV_DEVICES_CHANGED, NULL, 0, 0);
    if (fake_mic_path()) return;

    g_saved_uid = read_saved_input_uid();
    AudioDeviceID wanted = ca_resolve_saved_device(g_saved_uid);
    if (g_cap_state == CAP_IDLE) {
        if (g_audio && wanted != g_bound_device &&
            [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] == AVAuthorizationStatusAuthorized) {
            prepare_real_audio_on_audio_q(true);
        }
        return;
    }
    // Recording or tailing: if the resolved device changed (e.g. chosen mic unplugged -> fallback to default,
    // or default input switched while using System Default), rebind into the SAME active ring.
    if (wanted != 0 && wanted != g_bound_device && g_config_restarts < MW_CONFIG_MAX_RESTARTS) {
        g_config_restarts++;
        teardown_real_audio_on_audio_q();
        NSError *err = nil;
        if (!prepare_real_audio_on_audio_q(true) || ![g_audio startAndReturnError:&err]) {
            if (g_cap_state == CAP_TAILING) {
                finish_capture_on_audio_q(true, true);
            } else {
                atomic_store(&g_is_recording, false);
                atomic_store(&g_meter_active, false);
                atomic_store(&g_level, 0);
                dispatch_async(dispatch_get_main_queue(), ^{ mw_host_arm_cancel_key(false); });
                finish_capture_on_audio_q(false, true);
                mw_host_post_utf8(MW_EV_MIC_FAILED, "unavailable", 11, 0);
            }
        }
    }
}

static void install_ca_listeners(void) {
    static const AudioObjectPropertySelector sels[2] = {
        kAudioHardwarePropertyDevices,
        kAudioHardwarePropertyDefaultInputDevice
    };
    for (int i = 0; i < 2; i++) {
        AudioObjectPropertyAddress addr = {sels[i], kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
        AudioObjectAddPropertyListenerBlock(kAudioObjectSystemObject, &addr, g_audio_q,
            ^(UInt32 inNumberAddresses, const AudioObjectPropertyAddress *inAddresses) {
                (void)inNumberAddresses; (void)inAddresses;
                handle_device_list_or_default_changed_on_audio_q();
            });
    }
}

// =============================================================================
// 5. Public Audio Lifecycle & Recording Control
// =============================================================================

void mw_audio_init(void) {
    if (g_audio_q) return;
    dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
    g_audio_q = dispatch_queue_create("macwispr.audio", attr);
    g_saved_uid = read_saved_input_uid();
    install_ca_listeners();

    NSString *fake = fake_mic_path();
    if (fake) {
        dispatch_async(g_audio_q, ^{ ensure_fake_wav_loaded_on_audio_q(fake); });
        return;
    }
    if ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] == AVAuthorizationStatusAuthorized) {
        dispatch_async(g_audio_q, ^{ prepare_real_audio_on_audio_q(false); });
    }
}

void mw_audio_shutdown(void) {
    atomic_store(&g_shutting_down, true);
    atomic_store(&g_is_recording, false);
    atomic_store(&g_capturing, false);
    atomic_store(&g_meter_active, false);
    atomic_store(&g_level, 0);
    if (!g_audio_q) return;
    dispatch_sync(g_audio_q, ^{
        finish_capture_on_audio_q(false, true);
        teardown_real_audio_on_audio_q();
        free(g_fake_pcm);
        g_fake_pcm = NULL;
        g_fake_len = 0;
    });
}

bool mw_audio_is_recording(void) {
    return atomic_load(&g_is_recording);
}

bool mw_audio_is_capturing(void) {
    return atomic_load_explicit(&g_capturing, memory_order_acquire);
}

bool mw_audio_is_take_cancelled(uint64_t take) {
    return take == 0 || take <= atomic_load_explicit(&g_cancelled_up_to, memory_order_acquire);
}

void mw_set_input_device(const uint8_t *uid, uint64_t n) {
    @autoreleasepool {
        NSString *s = (uid && n > 0)
            ? ([[NSString alloc] initWithBytes:uid length:(NSUInteger)n encoding:NSUTF8StringEncoding] ?: @"")
            : @"";
        [NSUserDefaults.standardUserDefaults setObject:s forKey:kInputDeviceUIDKey];
        if (!g_audio_q) return;
        dispatch_async(g_audio_q, ^{
            g_saved_uid = [s copy];
            if (fake_mic_path()) return;
            AudioDeviceID wanted = ca_resolve_saved_device(g_saved_uid);
            if (wanted == g_bound_device) return;
            if (g_cap_state == CAP_IDLE) {
                if ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] == AVAuthorizationStatusAuthorized) {
                    prepare_real_audio_on_audio_q(true);
                }
            } else if (g_cap_state == CAP_RECORDING) {
                teardown_real_audio_on_audio_q();
                NSError *err = nil;
                if (!prepare_real_audio_on_audio_q(true) || ![g_audio startAndReturnError:&err]) {
                    atomic_store(&g_is_recording, false);
                    atomic_store(&g_meter_active, false);
                    atomic_store(&g_level, 0);
                    dispatch_async(dispatch_get_main_queue(), ^{ mw_host_arm_cancel_key(false); });
                    finish_capture_on_audio_q(false, true);
                    mw_host_post_utf8(MW_EV_MIC_FAILED, "unavailable", 11, 0);
                }
            }
        });
    }
}

void mw_record_start(void) {
    if (atomic_load(&g_shutting_down)) return;
    if (atomic_exchange(&g_is_recording, true)) return;

    uint64_t take = atomic_fetch_add(&g_next_take, 1) + 1;
    MWSampleRing *ring = mw_ring_create(MW_RING_RAM_CAP_SAMPLES, MW_RING_KEEP_TAIL_SAMPLES);
    if (!ring) {
        atomic_store(&g_is_recording, false);
        mw_host_post_utf8(MW_EV_MIC_FAILED, "oom", 3, 0);
        return;
    }

    atomic_store(&g_level, 0.0f);
    atomic_store(&g_meter_active, true);
    atomic_store_explicit(&g_capturing, true, memory_order_release);
    mw_transcribe_on_record_start(take);

    NSString *fake = fake_mic_path();
    if (!fake) {
        AVAuthorizationStatus auth = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio];
        if (auth == AVAuthorizationStatusDenied || auth == AVAuthorizationStatusRestricted) {
            atomic_store(&g_is_recording, false);
            atomic_store(&g_capturing, false);
            atomic_store(&g_meter_active, false);
            mw_ring_release(ring);
            mw_transcribe_wake_bg();
            mw_host_post_utf8(MW_EV_MIC_FAILED, "denied", 6, 0);
            return;
        }
        mw_host_arm_cancel_key(true);
    }

    // Install new session on g_audio_q: if a previous take is still in its release tail,
    // flush that previous take immediately (no lost take, no mixed samples!) before starting this one.
    mw_ring_retain(ring);
    dispatch_async(g_audio_q, ^{
        if (g_cap_state == CAP_TAILING) {
            // Submit previous take immediately; keep hardware running if real mic so switch is 0 ms!
            finish_capture_on_audio_q(true, fake != nil);
        } else if (g_cap_state == CAP_RECORDING) {
            finish_capture_on_audio_q(false, fake != nil);
        }
        // If cancelled before this start block ran, drop cleanly.
        if (mw_audio_is_take_cancelled(take) || atomic_load(&g_shutting_down)) {
            atomic_store_explicit(&g_capturing, false, memory_order_release);
            mw_ring_release(ring);
            mw_transcribe_wake_bg();
            return;
        }
        atomic_store_explicit(&g_capturing, true, memory_order_release);

        g_cap_state = CAP_RECORDING;
        g_cap_take = take;
        g_cap_ring = ring; // adopts retain
        g_config_restarts = 0;
        g_noise_floor = 0.004f;
        g_quiet_before_release_ms = 0.0;

        os_unfair_lock_lock(&g_session_lock);
        MWSampleRing *old_live = g_live_ring;
        mw_ring_retain(ring);
        g_live_ring = ring;
        g_live_take = take;
        os_unfair_lock_unlock(&g_session_lock);
        if (old_live) mw_ring_release(old_live);

        // If user already released the key (ultra-short tap before audio_q ran), skip opening hardware;
        // the queued mw_record_stop block right behind us will finalize cleanly without sticking!
        if (!atomic_load(&g_is_recording)) return;

        if (fake) {
            start_fake_mic_on_audio_q(fake, take, ring);
            return;
        }

        AVAuthorizationStatus auth = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio];
        if (auth == AVAuthorizationStatusNotDetermined) {
            [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL ok) {
                dispatch_async(g_audio_q, ^{
                    if (g_cap_take != take || g_cap_state != CAP_RECORDING) return;
                    if (!ok) {
                        atomic_store(&g_is_recording, false);
                        atomic_store(&g_meter_active, false);
                        dispatch_async(dispatch_get_main_queue(), ^{ mw_host_arm_cancel_key(false); });
                        finish_capture_on_audio_q(false, false);
                        mw_host_post_utf8(MW_EV_MIC_FAILED, "denied", 6, 0);
                    } else {
                        start_real_mic_on_audio_q(take);
                    }
                });
            }];
        } else {
            start_real_mic_on_audio_q(take);
        }
    });
    mw_ring_release(ring);
}

void mw_record_cancel(void) {
    atomic_store(&g_is_recording, false);
    atomic_store(&g_meter_active, false);
    atomic_store(&g_level, 0.0f);
    // Mark all takes up to and including the current take cancelled (atomic monotonic max).
    uint64_t cur = atomic_load(&g_next_take);
    uint64_t prev = atomic_load(&g_cancelled_up_to);
    while (cur > prev && !atomic_compare_exchange_weak(&g_cancelled_up_to, &prev, cur)) {}

    mw_host_arm_cancel_key(false);
    mw_transcribe_cancel_dictation();

    if (!g_audio_q) return;
    dispatch_async(g_audio_q, ^{
        if (g_cap_state != CAP_IDLE) {
            finish_capture_on_audio_q(false, true);
        }
    });
}

void mw_record_stop(void) {
    if (!atomic_exchange(&g_is_recording, false)) return;

    uint64_t stop_take = atomic_load(&g_next_take);

    // UI/window & meter react to release IMMEDIATELY (0 ms block on main thread).
    atomic_store(&g_meter_active, false);
    atomic_store(&g_level, 0.0f);
    mw_host_arm_cancel_key(false);

    // Abort any in-flight live partial right now so g_engine_q is idle by the time the tail finishes!
    mw_transcribe_prepare_final(stop_take);

    dispatch_async(g_audio_q, ^{
        if (g_cap_state != CAP_RECORDING || !g_cap_ring || g_cap_take != stop_take) return;
        if (mw_audio_is_take_cancelled(stop_take)) {
            finish_capture_on_audio_q(false, true);
            return;
        }

        // Ultra-short tap where hardware never even started: finalize immediately with 0 delay.
        bool is_fake = (fake_mic_path() != nil);
        bool hw_active = is_fake ? (g_fake_timer != nil) : (g_audio && g_audio.running);
        if (!hw_active) {
            finish_capture_on_audio_q(true, false);
            return;
        }

        bool already_quiet = (g_quiet_before_release_ms >= (double)MW_TAIL_QUIET_HOLD_MS);
        // Hardware-in-flight drain floor:
        // - Real mic: queried device buffer + latency + safety offset (15..40 ms).
        // - Fake mic: 0 ms if already quiet (adds ~0 ms), 20 ms (1 chunk) if mid-speech.
        double drain_ms = is_fake ? (already_quiet ? 0.0 : 20.0) : g_current_drain_ms;
        mw_tail_init(&g_tail, drain_ms, g_noise_floor, already_quiet);
        g_tail_start_ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        g_cap_state = CAP_TAILING;

        // If already quiet with 0 hardware drain (e.g. quiet fake mic), finish immediately!
        if (drain_ms == 0.0 && already_quiet) {
            finish_capture_on_audio_q(true, true);
            return;
        }

        // Initial deadline: short drain floor when already quiet (auto-extends to 200 ms if speech
        // arrives inside the in-flight hardware buffer), or hard 200 ms cap when speaking.
        int64_t deadline_ms = already_quiet
            ? (int64_t)ceil(drain_ms + 15.0)
            : (int64_t)MW_TAIL_HARD_CAP_MS;
        if (deadline_ms > MW_TAIL_HARD_CAP_MS) deadline_ms = MW_TAIL_HARD_CAP_MS;
        arm_tail_timer_on_audio_q(stop_take, deadline_ms);
    });
}

void mw_partial(void) {
    static CFTimeInterval last;
    if (getenv("MACWISPR_STILL")) { // tests: let everything come to rest between two drafts
        if (CACurrentMediaTime() - last < 1.1) return;
        last = CACurrentMediaTime();
    }
    if (!atomic_load(&g_is_recording)) return;
    MWSampleRing *ring = NULL;
    uint64_t take = 0;
    os_unfair_lock_lock(&g_session_lock);
    if (g_live_ring) {
        ring = g_live_ring;
        take = g_live_take;
        mw_ring_retain(ring);
    }
    os_unfair_lock_unlock(&g_session_lock);
    if (!ring) return;

    size_t count = 0;
    float *pcm = mw_ring_snapshot_tail(ring, MW_PARTIAL_WINDOW_SAMPLES, &count);
    mw_ring_release(ring);
    if (!pcm || count == 0) { free(pcm); return; }
    mw_transcribe_partial_buf(pcm, count, take);
}

double mw_level(void) {
    if (getenv("MACWISPR_STILL") && fake_mic_path()) return 0; // a still waveform, so that only events change the picture
    return atomic_load_explicit(&g_meter_active, memory_order_relaxed)
        ? (double)atomic_load_explicit(&g_level, memory_order_relaxed)
        : 0.0;
}
