// Audio capture, release-tail draining, bounded SampleRing, and Core Audio input device choice.
#ifndef MW_AUDIO_H
#define MW_AUDIO_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

enum {
    MW_SAMPLE_RATE = 16000,
    MW_PARTIAL_WINDOW_SAMPLES = 30 * MW_SAMPLE_RATE,
    MW_RING_RAM_CAP_SAMPLES = 90 * MW_SAMPLE_RATE,
    MW_RING_KEEP_TAIL_SAMPLES = 40 * MW_SAMPLE_RATE,
    MW_TAIL_HARD_CAP_MS = 200,
    MW_TAIL_QUIET_HOLD_MS = 40,
    MW_CONFIG_MAX_RESTARTS = 5,
};

// Event kinds shared with host.m / main.blood ; the rest are in host.m, paint.h, ui.h and meeting.m.
enum {
    MW_EV_KEY_DOWN = 1,
    MW_EV_KEY_UP = 2,
    MW_EV_CANCEL = 3,
    MW_EV_OPEN = 4,
    MW_EV_QUIT = 5,
    MW_EV_READY = 6,
    MW_EV_LOAD_FAILED = 7,
    MW_EV_PARTIAL = 8,
    MW_EV_FINAL = 9,
    MW_EV_FAILED = 10,
    MW_EV_MIC_FAILED = 11,
    MW_EV_FRAME = 12,
    MW_EV_DEVICES_CHANGED = 22,
};

// ---- Public FFI exports (Settings screen) ------------------------------------

// Writes connected input devices as UTF-8 "uid\tname" lines separated by '\n',
// sorted by display name. Returns bytes written (<= cap).
int64_t mw_input_devices(uint8_t *out, uint64_t cap);

// Writes the current system default input device's name (or "System Default").
// Returns bytes written (<= cap).
int64_t mw_default_input_name(uint8_t *out, uint64_t cap);

// Saves `inputDeviceUID` in NSUserDefaults (empty = system default) and rebinds
// the prepared or active recording engine to the resolved device.
void mw_set_input_device(const uint8_t *uid, uint64_t n);

// ---- Pure logic helpers (testable without audio hardware) --------------------

// Adaptive release-tail state machine.
// Ensures audio already in the hardware buffer at release is captured, then
// stops early once quiet, bounded by `hard_cap_ms` (~200 ms).
typedef struct {
    double hw_drain_ms;       // queried hardware buffer+latency floor (15..40 ms; 0 for fake quiet)
    double hard_cap_ms;       // hard upper bound (200 ms)
    double quiet_hold_ms;     // continuous quiet needed to stop early after speech (40 ms)
    float quiet_thresh;       // adaptive RMS threshold
    bool quiet_at_release;    // true when input was already quiet before release
    double elapsed_ms;        // audio duration received since release
    double quiet_run_ms;      // trailing continuous quiet duration
    bool got_post_release_buf;// at least one buffer arrived after release
} MWTailState;

void mw_tail_init(MWTailState *st, double hw_drain_ms, float noise_floor_rms,
                  bool quiet_at_release);
// Feeds newly captured 16 kHz mono samples during the tail.
// Returns true when it is safe to stop capturing and snapshot the take.
bool mw_tail_feed(MWTailState *st, const float *samples, size_t count);

// Pure device resolution rule (port of InputDeviceResolver.deviceToBind).
typedef struct {
    const char *uid;
    uint32_t device_id;
} MWDeviceEntry;

uint32_t mw_resolve_input_device(const char *requested_uid,
                                 const MWDeviceEntry *available,
                                 size_t available_count,
                                 uint32_t default_device_id);

// ---- Bounded SampleRing (RAM tail + unlinked PCM16 spill file) ---------------

typedef struct MWSampleRing MWSampleRing;

MWSampleRing *mw_ring_create(size_t ram_cap_samples, size_t keep_tail_samples);
void mw_ring_retain(MWSampleRing *ring);
void mw_ring_release(MWSampleRing *ring);
void mw_ring_append(MWSampleRing *ring, const float *samples, size_t count);
size_t mw_ring_count(MWSampleRing *ring);
// Copies up to `count` samples starting at `start` into `dst`. Returns samples copied.
size_t mw_ring_read_range(MWSampleRing *ring, size_t start, size_t count, float *dst);
// Allocates and returns a copy of the last `max_samples` (for live partials). Caller frees.
float *mw_ring_snapshot_tail(MWSampleRing *ring, size_t max_samples, size_t *out_count);

// ---- Internal lifecycle hooks (called by host.m) -----------------------------

// Callback from host.m to enqueue an event into the main ring buffer.
void mw_host_post_utf8(uint32_t kind, const char *utf8, size_t len, double value);

void mw_audio_init(void);
void mw_audio_shutdown(void);
bool mw_audio_is_recording(void);
bool mw_audio_is_capturing(void); // true during active recording AND release tail
bool mw_audio_is_take_cancelled(uint64_t take);

// Dictation recording control (called from host.m / Blood FFI).
void mw_record_start(void);
void mw_record_cancel(void);
void mw_record_stop(void);
void mw_partial(void);
double mw_level(void);

#ifdef __cplusplus
}
#endif

#endif
