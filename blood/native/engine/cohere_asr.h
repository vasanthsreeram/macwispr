/* C interface of nanoattention (include/cohere_asr.h, v0.3.91), Copyright (c) 2026 justrach, MIT
 * licence: licenses/nanoattention-MIT.txt. Same types, names and signatures, so a program can link
 * either library. In mlx-asm word timestamps are not implemented: cohere_asr_supports_timestamps
 * returns 0 and the *_detailed calls fail when timestamps != 0. */
#ifndef COHERE_ASR_H
#define COHERE_ASR_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct CohereAsrModel CohereAsrModel;

typedef struct {
    const char *language;      /* NULL or "auto", "en", "de", "ja", "zh", etc. */
    const char *mode;          /* NULL or "clean" | "verbatim" */
    int punctuation;           /* 1 = punctuate (default), 0 = no punctuation */
} CohereAsrOptions;

typedef struct {
    char *text;                /* NUL-terminated UTF-8 word text (owned by CohereAsrTranscript). */
    double start_s;            /* Word start time in seconds from the start of the audio. */
    double end_s;              /* Word end time in seconds from the start of the audio. */
} CohereAsrWord;

typedef struct {
    char *text;                /* NUL-terminated UTF-8 transcript (owned by CohereAsrTranscript). */
    CohereAsrWord *words;      /* Array of word_count timed words (NULL if word_count == 0). */
    size_t word_count;         /* Number of timed words in words[]. */
    size_t unaligned_words;    /* Words with CTC labels that could not be aligned. */
    char *alignment_error;     /* Optional warning when some words went unaligned (or NULL). */
    double mel_s;              /* Log-mel frontend time in seconds. */
    double encode_s;           /* Encoder time in seconds. */
    double decode_s;           /* Decoder time in seconds. */
    double heads_s;            /* Alignment heads compute time on host CPU in seconds. */
    double heads_wait_s;       /* Wait for alignment heads beyond decode overlap in seconds. */
    double align_s;            /* Forced alignment & word-boundary DP time in seconds. */
} CohereAsrTranscript;

/* Returns version string of the Cohere ASR runtime. */
const char *cohere_asr_version(void);

/* Returns last thread-local error message (or "" on none). */
const char *cohere_asr_last_error(void);

/* Opens a converted checkpoint directory (config.json + model.safetensors).
 * Returns NULL on failure (inspect cohere_asr_last_error()). */
CohereAsrModel *cohere_asr_open(const char *checkpoint_dir);

/* Frees model resources. Safe with NULL. */
void cohere_asr_close(CohereAsrModel *model);

/* Returns 1 if the checkpoint includes word-timestamp alignment heads and
 * tokenizers, 0 otherwise (including when model is NULL). */
int cohere_asr_supports_timestamps(CohereAsrModel *model);

/* Transcribes 16 kHz mono f32 PCM samples.
 * On success returns 0 and allocates UTF-8 NUL-terminated string at *out_text
 * (free via cohere_asr_free_text()). */
int cohere_asr_transcribe(
    CohereAsrModel *model,
    const float *pcm,
    size_t sample_count,
    const CohereAsrOptions *options,
    char **out_text
);

/* Transcribes a WAV file on disk into *out_text. */
int cohere_asr_transcribe_wav(
    CohereAsrModel *model,
    const char *wav_path,
    const CohereAsrOptions *options,
    char **out_text
);

/* Frees a string allocated by cohere_asr_transcribe*. */
void cohere_asr_free_text(char *text);

/* Transcribes 16 kHz mono f32 PCM samples into *out_result, optionally computing
 * word-level timestamps when timestamps != 0. Free with cohere_asr_free_transcript(). */
int cohere_asr_transcribe_detailed(
    CohereAsrModel *model,
    const float *pcm,
    size_t sample_count,
    const CohereAsrOptions *options,
    int timestamps,
    CohereAsrTranscript *out_result
);

/* Transcribes a WAV file on disk into *out_result, optionally computing word timestamps. */
int cohere_asr_transcribe_wav_detailed(
    CohereAsrModel *model,
    const char *wav_path,
    const CohereAsrOptions *options,
    int timestamps,
    CohereAsrTranscript *out_result
);

/* Frees all heap buffers owned by *result and zeroes the struct. Safe with NULL. */
void cohere_asr_free_transcript(CohereAsrTranscript *result);

/* Returns the active Metal device name (owned by model). */
const char *cohere_asr_device_name(const CohereAsrModel *model);

/* Returns the active Metal backend identifier (e.g. "metal4+mpp", "metal4", "metal3"). */
const char *cohere_asr_backend_name(const CohereAsrModel *model);

/* Returns the Metal device recommendedMaxWorkingSetSize in bytes. */
uint64_t cohere_asr_working_set_bytes(const CohereAsrModel *model);

/* Returns the effective available GPU/process memory budget in bytes
 * (bounded by os_proc_available_memory() on physical iOS devices). */
uint64_t cohere_asr_available_memory_bytes(const CohereAsrModel *model);

/* Releases temporary GPU/CPU scratch buffers, streaming caches, and repacked decoder
 * weights while keeping compiled Metal pipelines and the mapped checkpoint alive.
 * Subsequent transcription (or cohere_asr_warm()) re-packs weights in a few milliseconds.
 * Safe with NULL. */
void cohere_asr_trim_idle(CohereAsrModel *model);

/* Ensures GPU residency and repacked decoder weights are ready after cohere_asr_trim_idle().
 * No-op when already warm. Returns 0 on success. */
int cohere_asr_warm(CohereAsrModel *model);

/* Registers an optional cooperative cancellation flag polled at safe decode boundaries.
 * Pass NULL to clear. When non-zero during transcription, the call stops cleanly,
 * returns 5 without altering streaming prefix caches, and leaves the model ready. */
void cohere_asr_set_cancel_flag(CohereAsrModel *model, const volatile int *flag);

#ifdef __cplusplus
}
#endif

#endif
