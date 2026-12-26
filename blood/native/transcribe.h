// Speech engine queue, overlapping-window long-recording chunking, TranscriptStitch,
// dictation priority scheduling, and shared C transcription API for Meetings.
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
    // Cohere Nano encoder cap is 512 frames (40.96 s) and internal split is 35 s.
    // 30 s windows (375 enc frames) with 2 s overlap keep GPU arena O(30 s) (~18-20 MiB),
    // never trigger internal double-chunking, and match 1.4.0 TranscriptionEngine.swift.
    MW_CHUNK_WINDOW_SAMPLES = 30 * 16000,
    MW_CHUNK_OVERLAP_SAMPLES = 2 * 16000,
};

typedef struct {
    size_t start;
    size_t end;
} MWChunkWindow;

typedef void (*mw_transcribe_progress_fn)(double fraction, void *ctx);

// ---- Public FFI / C API (Meetings & shared transcription) --------------------

// Loads the Cohere model from `dir` asynchronously on the engine queue (posts EV_READY / EV_LOAD_FAILED).
void mw_load(const uint8_t *dir, uint64_t n);

// Transcribes either a 16 kHz mono float32 PCM buffer (`samples != NULL`) OR a WAV file
// (`wav_path != NULL` when `samples == NULL`) through the same overlapping-window + stitch
// pipeline on the shared engine queue. Synchronous for the caller (call off the main thread).
//
// Dictation always takes priority: this call yields whenever a dictation is active or pending
// and preempts its current window cleanly, resuming without losing audio once dictation finishes.
//
// Returns:
//   0 = ok (*out_text is malloc'd UTF-8; free with mw_free_text() or free())
//   1 = invalid args or model not loaded / failed to open
//   2 = WAV open/parse/read error
//   3 = speech engine error
//   4 = out of memory
//   5 = cancelled via *cancel_flag
int32_t mw_transcribe(const float *samples,
                      size_t sample_count,
                      const char *wav_path,
                      const char *language,
                      const volatile int *cancel_flag,
                      mw_transcribe_progress_fn progress,
                      void *progress_ctx,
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

// Exact port of TranscriptStitch.join over `count` UTF-8 strings. Returns malloc'd UTF-8 string.
char *mw_stitch_join(const char *const *parts, size_t count);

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
