// Speech engine queue, overlapping-window long-recording chunking, TranscriptStitch,
// 1.4.0 MeetingSegmenter pause-cut segmentation, dictation priority scheduling,
// and shared C transcription API for Meetings.
#ifndef MW_TRANSCRIBE_H
#define MW_TRANSCRIBE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct MWSampleRing MWSampleRing;

enum {
    // Dictation long-recording overlapping windows (Cohere Nano: 512 enc frames = 40.96 s,
    // internal split 35 s; 30 s / 2 s keeps GPU arena O(30 s) and matches 1.4.0).
    MW_CHUNK_WINDOW_SAMPLES = 30 * 16000,
    MW_CHUNK_OVERLAP_SAMPLES = 2 * 16000,

    // Meeting pause-cut segmentation constants (exact match to 1.4.0 MeetingSegmenter).
    MW_MEETING_FRAME_SAMPLES = 480,           // 30 ms at 16 kHz
    MW_MEETING_MAX_REGION_SAMPLES = 24 * 16000, // 24 s (single Cohere pass, no overlap)
    MW_MEETING_CUT_SEARCH_SAMPLES = 8 * 16000,  // search last 8 s for quietest cut frame
    MW_MEETING_PAD_SAMPLES = 8000,              // 0.5 s onset/offset pad
};

typedef struct {
    size_t start;
    size_t end;
} MWChunkWindow;

// Called once per finished timed part in Meetings mode (`on_part != NULL`).
// Threading: always invoked on the `mw_transcribe()` caller's thread (outside `g_engine_q`).
// Ownership: `text` is a borrowed NUL-terminated UTF-8 string valid only for the duration of
// the callback; copy it if you need to keep it after returning.
typedef void (*mw_transcribe_part_fn)(size_t start_sample,
                                      size_t end_sample,
                                      const char *text,
                                      void *ctx);

// Called with progress fraction in [0.0, 1.0] on the `mw_transcribe()` caller's thread.
typedef void (*mw_transcribe_progress_fn)(double fraction, void *ctx);

// ---- Public FFI / C API (Meetings & shared transcription) --------------------

// Loads the Cohere model from `dir` asynchronously on the engine queue (posts EV_READY / EV_LOAD_FAILED).
void mw_load(const uint8_t *dir, uint64_t n);

// Transcribes either a 16 kHz mono float32 PCM buffer (`samples != NULL`) OR a WAV file
// (`wav_path != NULL` when `samples == NULL`) on the shared engine queue.
//
// Modes:
//   - Meetings / timed parts (`on_part != NULL`):
//     Streams the WAV in bounded chunks (~1.9 MB) to measure 30 ms frame levels, cuts at pauses
//     using the exact 1.4.0 MeetingSegmenter rules (max 24 s, skips silent stretches), runs each
//     non-overlapping region as one pass, and reports `(start_sample, end_sample, text)` via
//     `on_part` as each part finishes with nothing repeated from the part before. `out_text`
//     may be NULL (or non-NULL to also receive the space-joined text).
//   - Joined text (`on_part == NULL`):
//     Splits into overlapping 30 s / 2 s windows stitched via TranscriptStitch into `*out_text`
//     (`out_text` must be non-NULL).
//
// Priority & errors:
//   - Synchronous; call from a background thread (never main thread or engine queue).
//   - `on_part` and `progress` run on the caller's thread after releasing `g_engine_q`.
//   - Dictation always takes priority: waits between parts and cooperatively preempts an active
//     part mid-decode, retrying it transparently once dictation finishes.
//   - Any failed part or WAV read error stops immediately and returns non-zero (never silently
//     dropped) so Retry works.
//
// Returns:
//   0 = ok (*out_text, if requested, is malloc'd UTF-8; free with mw_free_text() or free())
//   1 = invalid args or model not loaded / failed to open
//   2 = WAV open/parse/read I/O error
//   3 = speech engine transcription error on a part
//   4 = out of memory
//   5 = cancelled via *cancel_flag
int32_t mw_transcribe(const float *samples,
                      size_t sample_count,
                      const char *wav_path,
                      const char *language,
                      const volatile int *cancel_flag,
                      mw_transcribe_part_fn on_part,
                      mw_transcribe_progress_fn progress,
                      void *callback_ctx,
                      char **out_text);

// Frees a string returned by `mw_transcribe`. Safe with NULL.
void mw_free_text(char *text);

// ---- Pure logic helpers (testable without GPU / model) -----------------------

// Exact port of AudioChunkPlanner.windows. If `out == NULL` or `cap == 0`, returns total count.
size_t mw_plan_windows(size_t sample_count,
                       size_t window_samples,
                       size_t overlap_samples,
                       MWChunkWindow *out,
                       size_t cap);

// Exact port of MeetingSegmenter.frameLevels (480-sample / 30 ms frames -> dBFS).
// Writes `sample_count / 480` values into `out_db`. Returns count written.
size_t mw_meeting_frame_levels(const float *samples, size_t sample_count, float *out_db);

// Exact port of MeetingSegmenter.regions over precomputed 30 ms frame levels.
// Returns non-overlapping speech regions [start, end) in sample units.
// If `out == NULL` or `cap == 0`, returns total region count.
size_t mw_meeting_regions(const float *levels,
                          size_t level_count,
                          size_t total_samples,
                          MWChunkWindow *out,
                          size_t cap);

// Joins texts of overlapping parts: TranscriptStitch.join, and a word cut in two at the seam does not keep the rest from
// matching. Returns malloc'd UTF-8 string.
char *mw_stitch_join(const char *const *parts, size_t count);

// Where to end a part of a long dictation: the middle of a pause in its last 8 s, or 0.
size_t mw_pause_cut(const float *samples, size_t count);

// ---- Internal lifecycle & dictation hooks (called by host.m / audio.m) -------

void mw_transcribe_init(void);
void mw_transcribe_shutdown(void);
void mw_transcribe_on_record_start(uint64_t take);
void mw_transcribe_prepare_final(uint64_t take);
void mw_transcribe_cancel_dictation(void);
void mw_transcribe_wake_bg(void);
// Takes ownership of `pcm` (freed internally).
void mw_transcribe_partial_buf(float *pcm, size_t count, uint64_t take);
// Takes ownership of `ring` (released internally).
void mw_transcribe_final_ring(MWSampleRing *ring, uint64_t take);

#ifdef __cplusplus
}
#endif

#endif
