// Speech engine queue, overlapping-window long-recording chunking, TranscriptStitch,
// 1.4.0 MeetingSegmenter pause-cut segmentation, streaming WAV reader, dictation priority
// scheduling, and shared mw_transcribe() C API for Meetings.
#import <Accelerate/Accelerate.h>
#import <Foundation/Foundation.h>
#include "audio.h"
#include "cohere_asr.h"
#include "transcribe.h"
#include <fcntl.h>
#include <float.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <unistd.h>

static const int64_t kIdleSeconds = 180;
static const float kSpeechPeakMin = 0.0005f;
static const size_t kMinSpeechSamples = MW_SAMPLE_RATE / 4; // 0.25 s

// Forward hook implemented in host.m
extern void mw_host_rehearse_if_fake(void);

// =============================================================================
// 1. Pure Logic: AudioChunkPlanner, MeetingSegmenter & TranscriptStitch (1.4.0)
// =============================================================================

size_t mw_plan_windows(size_t sample_count,
                       size_t window_samples,
                       size_t overlap_samples,
                       MWChunkWindow *out,
                       size_t cap) {
    if (sample_count == 0) return 0;
    size_t window = window_samples > 0 ? window_samples : 1;
    size_t overlap = overlap_samples < window ? overlap_samples : (window - 1);
    size_t step = window - overlap;

    if (sample_count <= window) {
        if (out && cap > 0) out[0] = (MWChunkWindow){.start = 0, .end = sample_count};
        return 1;
    }

    size_t count = 0;
    size_t start = 0;
    while (start < sample_count) {
        size_t end = start + window;
        if (end > sample_count) end = sample_count;
        if (out && count < cap) out[count] = (MWChunkWindow){.start = start, .end = end};
        count++;
        if (end >= sample_count) break;
        start += step;
    }
    return count;
}

size_t mw_meeting_frame_levels(const float *samples, size_t sample_count, float *out_db) {
    if (!samples || !out_db) return 0;
    const size_t n = sample_count / MW_MEETING_FRAME_SAMPLES;
    for (size_t f = 0; f < n; f++) {
        float rms = 0.0f;
        vDSP_rmsqv(samples + f * MW_MEETING_FRAME_SAMPLES, 1, &rms, (vDSP_Length)MW_MEETING_FRAME_SAMPLES);
        if (rms < 1e-6f) rms = 1e-6f;
        out_db[f] = 20.0f * log10f(rms);
    }
    return n;
}

static int cmp_float_asc(const void *a, const void *b) {
    float x = *(const float *)a, y = *(const float *)b;
    return (x > y) - (x < y);
}

// 10th percentile of non-digital-silence (> -110 dBFS) frames (exact port of MeetingSegmenter.noiseFloor).
static float meeting_noise_floor(const float *levels, size_t n) {
    if (!levels || n == 0) return -120.0f;
    float *live = malloc(n * sizeof(float));
    if (!live) return -120.0f;
    size_t m = 0;
    for (size_t i = 0; i < n; i++) {
        if (levels[i] > -110.0f) live[m++] = levels[i];
    }
    if (m == 0) {
        free(live);
        return -120.0f;
    }
    qsort(live, m, sizeof(float), cmp_float_asc);
    size_t idx = m / 10;
    if (idx >= m) idx = m - 1;
    float floor_db = live[idx];
    free(live);
    return floor_db;
}

typedef struct {
    size_t start;
    size_t end;
    size_t speech;
} MWFrameRun;

// Exact port of Sources/MacWisprCore/MeetingSegmenter.swift (`regions` + `split`).
size_t mw_meeting_regions(const float *levels,
                          size_t level_count,
                          size_t total_samples,
                          MWChunkWindow *out,
                          size_t cap) {
    if (!levels || level_count == 0 || total_samples == 0) return 0;

    // 1.4.0 MeetingSegmenter.Config defaults
    const float margin_db = 9.0f;
    const float abs_floor_db = -50.0f;
    const float ceiling_db = -35.0f;
    const double frame_sec = (double)MW_MEETING_FRAME_SAMPLES / (double)MW_SAMPLE_RATE; // 0.03 s
    const size_t merge_gap = (size_t)llround(0.6 / frame_sec); // 20 frames
    const size_t min_speech = (size_t)llround(0.3 / frame_sec); // 10 frames
    const size_t pad = MW_MEETING_PAD_SAMPLES;                 // 8000 (0.5 s)
    const size_t max_len = MW_MEETING_MAX_REGION_SAMPLES;      // 384000 (24 s)
    const size_t search = MW_MEETING_CUT_SEARCH_SAMPLES;       // 128000 (8 s)

    float nf = meeting_noise_floor(levels, level_count);
    float thr = nf + margin_db;
    if (thr < abs_floor_db) thr = abs_floor_db;
    if (thr > ceiling_db) thr = ceiling_db;

    MWFrameRun *runs = NULL;
    size_t n_runs = 0, cap_runs = 0;
    size_t f = 0;
    while (f < level_count) {
        if (!(levels[f] > thr)) { f++; continue; }
        size_t end = f;
        while (end < level_count && levels[end] > thr) end++;
        size_t cnt = end - f;
        if (n_runs > 0 && f - runs[n_runs - 1].end <= merge_gap) {
            runs[n_runs - 1].end = end;
            runs[n_runs - 1].speech += cnt;
        } else {
            if (n_runs == cap_runs) {
                size_t next = cap_runs ? cap_runs * 2 : 64;
                MWFrameRun *grown = realloc(runs, next * sizeof(MWFrameRun));
                if (!grown) { free(runs); return 0; }
                runs = grown;
                cap_runs = next;
            }
            runs[n_runs++] = (MWFrameRun){.start = f, .end = end, .speech = cnt};
        }
        f = end;
    }

    size_t emitted = 0;
    size_t last_end = 0;
    for (size_t ri = 0; ri < n_runs; ri++) {
        if (runs[ri].speech < min_speech) continue;
        size_t raw_start = runs[ri].start * MW_MEETING_FRAME_SAMPLES;
        size_t start = raw_start > pad ? (raw_start - pad) : 0;
        size_t end = runs[ri].end * MW_MEETING_FRAME_SAMPLES + pad;
        if (end > total_samples) end = total_samples;
        if (emitted > 0 && start < last_end) start = last_end;
        if (start >= end) continue;

        // Split long regions at the quietest frame in the last `search` samples before `max_len`.
        size_t cur = start;
        while (end - cur > max_len) {
            size_t hard_end = cur + max_len;
            size_t half = cur + max_len / 2;
            size_t search_from = hard_end > search ? (hard_end - search) : 0;
            size_t lo = (half > search_from ? half : search_from) / MW_MEETING_FRAME_SAMPLES;
            size_t hi = hard_end / MW_MEETING_FRAME_SAMPLES;
            size_t cut_frame = hi;
            float quietest = FLT_MAX;
            if (lo < hi) {
                size_t lim = hi < level_count ? hi : level_count;
                for (size_t fr = lo; fr < lim; fr++) {
                    if (levels[fr] < quietest) {
                        quietest = levels[fr];
                        cut_frame = fr;
                    }
                }
            }
            size_t cut = cut_frame * MW_MEETING_FRAME_SAMPLES;
            if (cut > hard_end) cut = hard_end;
            if (cut <= cur) cut = cur + 1;
            if (out && emitted < cap) out[emitted] = (MWChunkWindow){.start = cur, .end = cut};
            emitted++;
            last_end = cut;
            cur = cut;
        }
        if (cur < end) {
            if (out && emitted < cap) out[emitted] = (MWChunkWindow){.start = cur, .end = end};
            emitted++;
            last_end = end;
        }
    }

    free(runs);
    return emitted;
}

static NSString *stitch_match_key(NSString *word) {
    NSString *lower = word.lowercaseString;
    NSCharacterSet *alnum = NSCharacterSet.alphanumericCharacterSet;
    NSMutableString *key = [NSMutableString stringWithCapacity:lower.length];
    NSUInteger len = lower.length;
    NSUInteger i = 0;
    while (i < len) {
        unichar c0 = [lower characterAtIndex:i];
        UTF32Char cp = c0;
        NSUInteger step = 1;
        if (c0 >= 0xD800 && c0 <= 0xDBFF && i + 1 < len) {
            unichar c1 = [lower characterAtIndex:i + 1];
            if (c1 >= 0xDC00 && c1 <= 0xDFFF) {
                cp = 0x10000u + (((UTF32Char)(c0 - 0xD800) << 10) | (UTF32Char)(c1 - 0xDC00));
                step = 2;
            }
        }
        if ([alnum longCharacterIsMember:cp]) {
            [key appendString:[lower substringWithRange:NSMakeRange(i, step)]];
        }
        i += step;
    }
    return key;
}

static NSArray<NSString *> *stitch_words(NSString *text) {
    NSCharacterSet *ws = NSCharacterSet.whitespaceAndNewlineCharacterSet;
    NSMutableArray<NSString *> *words = [NSMutableArray new];
    NSUInteger len = text.length, i = 0;
    while (i < len) {
        while (i < len && [ws characterIsMember:[text characterAtIndex:i]]) i++;
        if (i >= len) break;
        NSUInteger start = i;
        while (i < len && ![ws characterIsMember:[text characterAtIndex:i]]) i++;
        [words addObject:[text substringWithRange:NSMakeRange(start, i - start)]];
    }
    return words;
}

static NSString *stitch_append_ns(NSString *committed, NSString *incoming) {
    NSCharacterSet *ws = NSCharacterSet.whitespaceAndNewlineCharacterSet;
    NSString *next = [incoming stringByTrimmingCharactersInSet:ws];
    if (next.length == 0) return committed ?: @"";
    NSString *base = [(committed ?: @"") stringByTrimmingCharactersInSet:ws];
    if (base.length == 0) return next;

    NSArray<NSString *> *baseWords = stitch_words(base);
    NSArray<NSString *> *nextWords = stitch_words(next);
    if (baseWords.count == 0 || nextWords.count == 0) {
        return [NSString stringWithFormat:@"%@ %@", base, next];
    }

    NSUInteger maxOverlap = MIN((NSUInteger)12, MIN(baseWords.count, nextWords.count));
    NSMutableArray<NSString *> *baseKeys = [NSMutableArray arrayWithCapacity:maxOverlap];
    NSMutableArray<NSString *> *nextKeys = [NSMutableArray arrayWithCapacity:maxOverlap];
    for (NSUInteger i = baseWords.count - maxOverlap; i < baseWords.count; i++) {
        [baseKeys addObject:stitch_match_key(baseWords[i])];
    }
    for (NSUInteger i = 0; i < maxOverlap; i++) {
        [nextKeys addObject:stitch_match_key(nextWords[i])];
    }

    NSUInteger overlap = 0;
    for (NSUInteger k = maxOverlap; k >= 1; k--) {
        bool match = true;
        for (NSUInteger j = 0; j < k; j++) {
            if (![baseKeys[maxOverlap - k + j] isEqualToString:nextKeys[j]]) {
                match = false;
                break;
            }
        }
        if (match) { overlap = k; break; }
    }
    // The cut can go through a word: up to two words at the end of the old text and at the start of the new one
    // may be wrong. The other side heard them whole, so they give way when at least two words between them agree.
    if (overlap < 3) {
        NSUInteger best = overlap, tail = 0, head = 0;
        for (NSUInteger a = 0; a <= 2; a++) {
            for (NSUInteger b = 0; b <= 2; b++) {
                if (a + b == 0) continue;
                for (NSUInteger k = maxOverlap - MIN(maxOverlap, MAX(a, b)); k >= 2 && k > best; k--) {
                    bool match = true;
                    for (NSUInteger j = 0; j < k && match; j++) match = [baseKeys[maxOverlap - a - k + j] isEqualToString:nextKeys[b + j]];
                    if (match) { best = k; tail = a; head = b; }
                }
            }
        }
        if (best > overlap) {
            overlap = head + best;
            if (overlap == nextWords.count) return base;
            if (tail) base = [[baseWords subarrayWithRange:NSMakeRange(0, baseWords.count - tail)] componentsJoinedByString:@" "];
        }
    }
    if (overlap == nextWords.count) return base;
    NSArray<NSString *> *rest = [nextWords subarrayWithRange:NSMakeRange(overlap, nextWords.count - overlap)];
    if (rest.count == 0) return base;
    return [NSString stringWithFormat:@"%@ %@", base, [rest componentsJoinedByString:@" "]];
}

// Where a part of a long dictation ends: in the middle of the longest pause of its last 8 s. 0: there is no pause of 0.24 s.
size_t mw_pause_cut(const float *samples, size_t count) {
    size_t n = count / MW_MEETING_FRAME_SAMPLES;
    float *level = n ? malloc(n * sizeof(float)) : NULL;
    if (!level) return 0;
    mw_meeting_frame_levels(samples, count, level);
    float limit = meeting_noise_floor(level, n) + 9.0f;
    limit = limit < -50.0f ? -50.0f : limit > -35.0f ? -35.0f : limit;
    size_t from = n - MIN(n, (size_t)(MW_MEETING_CUT_SEARCH_SAMPLES / MW_MEETING_FRAME_SAMPLES));
    size_t run = 0, longest = 7, cut = 0;
    for (size_t f = from; f < n; f++) {
        run = level[f] <= limit ? run + 1 : 0;
        if (run > longest) { longest = run; cut = (f + 1 - run / 2) * MW_MEETING_FRAME_SAMPLES; }
    }
    free(level);
    return cut;
}

char *mw_stitch_join(const char *const *parts, size_t count) {
    @autoreleasepool {
        NSString *acc = @"";
        for (size_t i = 0; i < count; i++) {
            if (!parts || !parts[i]) continue;
            NSString *p = [NSString stringWithUTF8String:parts[i]];
            if (p) acc = stitch_append_ns(acc, p);
        }
        acc = [acc stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        const char *u = acc.UTF8String ?: "";
        return strdup(u);
    }
}

// =============================================================================
// 2. Streaming WAV Reader (bounded O(window) RAM, any rate/channels/PCM16-32/f32)
// =============================================================================

typedef struct {
    int fd;
    uint64_t data_off;
    uint64_t total_src_frames;
    size_t total_16k_samples;
    uint32_t sample_rate;
    uint16_t channels;
    uint16_t bits;
    bool is_float;
} MWWavStream;

static uint16_t wav_rd16(const uint8_t *p) { return (uint16_t)(p[0] | ((uint16_t)p[1] << 8)); }
static uint32_t wav_rd32(const uint8_t *p) {
    return (uint32_t)wav_rd16(p) | ((uint32_t)wav_rd16(p + 2) << 16);
}

static bool pread_exact(int fd, void *buf, size_t n, off_t off) {
    uint8_t *p = (uint8_t *)buf;
    size_t got = 0;
    while (got < n) {
        ssize_t r = pread(fd, p + got, n - got, off + (off_t)got);
        if (r <= 0) return false;
        got += (size_t)r;
    }
    return true;
}

static int wav_stream_open(MWWavStream *w, const char *path) {
    memset(w, 0, sizeof(*w));
    w->fd = -1;
    if (!path || !*path) return -1;
    int fd = open(path, O_RDONLY);
    if (fd < 0) return -1;
    struct stat st;
    if (fstat(fd, &st) != 0 || st.st_size < 44) { close(fd); return -1; }
    uint64_t file_len = (uint64_t)st.st_size;

    uint8_t hdr[12];
    if (!pread_exact(fd, hdr, 12, 0) || memcmp(hdr, "RIFF", 4) != 0 || memcmp(hdr + 8, "WAVE", 4) != 0) {
        close(fd);
        return -1;
    }

    uint16_t fmt = 0, ch = 0, bits = 0;
    uint32_t rate = 0;
    uint64_t data_off = 0, data_len = 0;
    uint64_t at = 12;
    while (at + 8 <= file_len) {
        uint8_t chdr[8];
        if (!pread_exact(fd, chdr, 8, (off_t)at)) break;
        uint32_t sz = wav_rd32(chdr + 4);
        uint64_t left = file_len - at - 8;
        uint64_t have = sz < left ? sz : left;
        if (memcmp(chdr, "fmt ", 4) == 0) {
            if (have < 16) { close(fd); return -1; }
            uint8_t fb[40];
            size_t to_read = have < sizeof(fb) ? (size_t)have : sizeof(fb);
            if (!pread_exact(fd, fb, to_read, (off_t)(at + 8))) { close(fd); return -1; }
            fmt = wav_rd16(fb);
            ch = wav_rd16(fb + 2);
            rate = wav_rd32(fb + 4);
            bits = wav_rd16(fb + 14);
            if (fmt == 0xFFFE && to_read >= 26) fmt = wav_rd16(fb + 24);
        } else if (memcmp(chdr, "data", 4) == 0) {
            data_off = at + 8;
            data_len = have;
            if (rate > 0 && ch > 0 && bits > 0) break;
        }
        uint64_t adv = 8ULL + (uint64_t)sz + (uint64_t)(sz & 1u);
        if (adv == 0 || at + adv <= at) break;
        at += adv;
    }

    bool is_float = (fmt == 3);
    if (!data_off || ch == 0 || rate == 0 ||
        !(is_float ? bits == 32 : (fmt == 1 && (bits == 16 || bits == 24 || bits == 32)))) {
        close(fd);
        return -1;
    }
    uint64_t frame_bytes = (uint64_t)(bits / 8) * ch;
    uint64_t frames = frame_bytes ? (data_len / frame_bytes) : 0;

    w->fd = fd;
    w->data_off = data_off;
    w->total_src_frames = frames;
    w->sample_rate = rate;
    w->channels = ch;
    w->bits = bits;
    w->is_float = is_float;
    if (rate == MW_SAMPLE_RATE) {
        w->total_16k_samples = (size_t)frames;
    } else {
        double step = (double)rate / (double)MW_SAMPLE_RATE;
        w->total_16k_samples = (size_t)floor((double)frames / step);
    }
    return 0;
}

static void wav_stream_close(MWWavStream *w) {
    if (w && w->fd >= 0) {
        close(w->fd);
        w->fd = -1;
    }
}

static inline float wav_decode_sample(const uint8_t *p, uint16_t bits, bool is_float) {
    if (is_float) {
        uint32_t u = wav_rd32(p);
        float f;
        memcpy(&f, &u, 4);
        return f;
    }
    if (bits == 16) return (float)(int16_t)wav_rd16(p) / 32768.0f;
    if (bits == 24) {
        int32_t v = (int32_t)(((uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16)) << 8) >> 8;
        return (float)v / 8388608.0f;
    }
    return (float)(int32_t)wav_rd32(p) / 2147483648.0f;
}

// Reads source frames [src_start .. src_start + src_count) as mono float32 into `mono_dst`.
// Sets `*io_err = true` if pread fails or OOM occurs.
static size_t wav_read_mono_frames(const MWWavStream *w, uint64_t src_start, size_t src_count,
                                   float *mono_dst, bool *io_err) {
    if (src_start >= w->total_src_frames || src_count == 0) return 0;
    if (src_start + src_count > w->total_src_frames) src_count = (size_t)(w->total_src_frames - src_start);
    const size_t width = w->bits / 8;
    const size_t frame_bytes = width * w->channels;
    const size_t stripe_frames = 8192;
    uint8_t *raw = malloc(stripe_frames * frame_bytes);
    if (!raw) { if (io_err) *io_err = true; return 0; }

    size_t done = 0;
    while (done < src_count) {
        size_t chunk = src_count - done;
        if (chunk > stripe_frames) chunk = stripe_frames;
        off_t off = (off_t)(w->data_off + (src_start + done) * frame_bytes);
        if (!pread_exact(w->fd, raw, chunk * frame_bytes, off)) {
            if (io_err) *io_err = true;
            break;
        }

        if (!w->is_float && w->bits == 16 && w->channels == 1) {
            vDSP_vflt16((const int16_t *)raw, 1, mono_dst + done, 1, (vDSP_Length)chunk);
            float inv = 1.0f / 32768.0f;
            vDSP_vsmul(mono_dst + done, 1, &inv, mono_dst + done, 1, (vDSP_Length)chunk);
        } else if (w->is_float && w->channels == 1) {
            memcpy(mono_dst + done, raw, chunk * sizeof(float));
        } else {
            float inv_ch = 1.0f / (float)w->channels;
            for (size_t f = 0; f < chunk; f++) {
                float sum = 0.0f;
                const uint8_t *fp = raw + f * frame_bytes;
                for (uint16_t c = 0; c < w->channels; c++) {
                    sum += wav_decode_sample(fp + c * width, w->bits, w->is_float);
                }
                mono_dst[done + f] = sum * inv_ch;
            }
        }
        done += chunk;
    }
    free(raw);
    return done;
}

// Reads 16 kHz mono samples [start_16k .. start_16k + count_16k) into `dst`.
static size_t wav_stream_read_16k(const MWWavStream *w, size_t start_16k, size_t count_16k,
                                  float *dst, bool *io_err) {
    if (!w || w->fd < 0 || start_16k >= w->total_16k_samples || count_16k == 0) return 0;
    if (start_16k + count_16k > w->total_16k_samples) count_16k = w->total_16k_samples - start_16k;
    if (w->sample_rate == MW_SAMPLE_RATE) {
        return wav_read_mono_frames(w, (uint64_t)start_16k, count_16k, dst, io_err);
    }

    double step = (double)w->sample_rate / (double)MW_SAMPLE_RATE;
    uint64_t src_from = (uint64_t)floor((double)start_16k * step);
    uint64_t src_to = (uint64_t)ceil((double)(start_16k + count_16k) * step) + 2ULL;
    if (src_to > w->total_src_frames) src_to = w->total_src_frames;
    if (src_to <= src_from) return 0;

    size_t src_n = (size_t)(src_to - src_from);
    float *mono = malloc(src_n * sizeof(float));
    if (!mono) { if (io_err) *io_err = true; return 0; }
    size_t got = wav_read_mono_frames(w, src_from, src_n, mono, io_err);
    if (got == 0 || (io_err && *io_err)) { free(mono); return 0; }

    for (size_t i = 0; i < count_16k; i++) {
        double from = (double)(start_16k + i) * step - (double)src_from;
        if (from < 0.0) from = 0.0;
        size_t a = (size_t)floor(from);
        if (step > 1.0) {
            size_t b = (size_t)floor(from + step);
            if (b < a + 1) b = a + 1;
            if (b > got) b = got;
            if (a >= got) { dst[i] = 0.0f; continue; }
            float sum = 0.0f;
            for (size_t j = a; j < b; j++) sum += mono[j];
            dst[i] = sum / (float)(b - a);
        } else {
            if (a >= got) a = got - 1;
            size_t b = (a + 1 < got) ? (a + 1) : (got - 1);
            float frac = (float)(from - floor(from));
            dst[i] = mono[a] + (mono[b] - mono[a]) * frac;
        }
    }
    free(mono);
    return count_16k;
}

// Streams 30 ms frame loudness levels for pause-cut segmentation using bounded RAM (~480 KB/hr
// for the output levels array + ~480 KB scratch buffer; never materializes a whole WAV).
static int32_t compute_meeting_regions(const float *samples,
                                       const MWWavStream *wav,
                                       size_t total_samples,
                                       const volatile int *cancel_flag,
                                       MWChunkWindow **out_wins,
                                       size_t *out_count) {
    *out_wins = NULL;
    *out_count = 0;
    size_t n_frames = total_samples / MW_MEETING_FRAME_SAMPLES;
    if (n_frames == 0) return 0;

    float *levels = malloc(n_frames * sizeof(float));
    if (!levels) return 4;

    if (samples) {
        mw_meeting_frame_levels(samples, total_samples, levels);
    } else {
        // Stream in 7.5 s (250 * 480 = 120,000 samples = 480 KB) blocks so RAM stays tiny.
        const size_t block_frames = 250;
        const size_t block_samples = block_frames * MW_MEETING_FRAME_SAMPLES;
        float *buf = malloc(block_samples * sizeof(float));
        if (!buf) { free(levels); return 4; }
        size_t pos = 0, f_at = 0;
        while (f_at < n_frames) {
            if (cancel_flag && *cancel_flag) { free(buf); free(levels); return 5; }
            size_t rem_frames = n_frames - f_at;
            size_t take_frames = rem_frames < block_frames ? rem_frames : block_frames;
            size_t want = take_frames * MW_MEETING_FRAME_SAMPLES;
            bool io_err = false;
            size_t got = wav_stream_read_16k(wav, pos, want, buf, &io_err);
            if (io_err || got < MW_MEETING_FRAME_SAMPLES) {
                free(buf);
                free(levels);
                return 2;
            }
            size_t got_frames = mw_meeting_frame_levels(buf, got, levels + f_at);
            f_at += got_frames;
            pos += got_frames * MW_MEETING_FRAME_SAMPLES;
        }
        free(buf);
    }

    size_t n_reg = mw_meeting_regions(levels, n_frames, total_samples, NULL, 0);
    if (n_reg > 0) {
        MWChunkWindow *wins = calloc(n_reg, sizeof(MWChunkWindow));
        if (!wins) { free(levels); return 4; }
        mw_meeting_regions(levels, n_frames, total_samples, wins, n_reg);
        *out_wins = wins;
        *out_count = n_reg;
    }
    free(levels);
    return 0;
}

// =============================================================================
// 3. Engine Queue, Idle Trim & Dictation Priority Coordinator
// =============================================================================

// MacWispr writes English; the model is told so, instead of guessing from the sound.
static const char *const kLanguage = "en";

static dispatch_queue_t g_engine_q; // serial: owns g_model & g_model_dir
static CohereAsrModel *g_model;
static NSString *g_model_dir;
static _Atomic uint64_t g_used;
static _Atomic bool g_shutting_down;

// Dictation live/final coordination
static _Atomic bool g_partial_busy;
static _Atomic uint64_t g_live_dictation_take;
static _Atomic uint64_t g_want_final_take;
static volatile int g_cancel_partial;

// Priority coordination: dictation always preempts background mw_transcribe() jobs.
static pthread_mutex_t g_bg_serial_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t g_prio_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_prio_cv = PTHREAD_COND_INITIALIZER;
static _Atomic int g_dictation_pending;
static volatile int g_bg_preempt;

static void prio_dictation_begin(void) {
    atomic_fetch_add_explicit(&g_dictation_pending, 1, memory_order_acq_rel);
    g_bg_preempt = 1;
}

static void prio_dictation_end(void) {
    if (atomic_fetch_sub_explicit(&g_dictation_pending, 1, memory_order_acq_rel) == 1) {
        if (!mw_audio_is_capturing()) g_bg_preempt = 0;
        pthread_mutex_lock(&g_prio_mu);
        pthread_cond_broadcast(&g_prio_cv);
        pthread_mutex_unlock(&g_prio_mu);
    }
}

static bool bg_should_yield(void) {
    return atomic_load_explicit(&g_dictation_pending, memory_order_acquire) > 0 || mw_audio_is_capturing();
}

// Waits until no dictation is recording/tailing/queued. Polls cancel_flag every 50 ms.
static bool bg_wait_for_dictation(const volatile int *cancel_flag) {
    while (bg_should_yield()) {
        if (atomic_load(&g_shutting_down) || (cancel_flag && *cancel_flag)) return false;
        struct timeval tv;
        gettimeofday(&tv, NULL);
        struct timespec ts;
        ts.tv_sec = tv.tv_sec;
        ts.tv_nsec = (tv.tv_usec + 50000L) * 1000L;
        if (ts.tv_nsec >= 1000000000L) { ts.tv_sec += 1; ts.tv_nsec -= 1000000000L; }
        pthread_mutex_lock(&g_prio_mu);
        if (bg_should_yield() && !atomic_load(&g_shutting_down) && !(cancel_flag && *cancel_flag)) {
            pthread_cond_timedwait(&g_prio_cv, &g_prio_mu, &ts);
        }
        pthread_mutex_unlock(&g_prio_mu);
    }
    return !(atomic_load(&g_shutting_down) || (cancel_flag && *cancel_flag));
}

static void free_when_idle(void) {
    uint64_t mark = atomic_fetch_add(&g_used, 1) + 1;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, kIdleSeconds * NSEC_PER_SEC), g_engine_q, ^{
        if (mark != atomic_load(&g_used) || !g_model || mw_audio_is_capturing() ||
            atomic_load(&g_dictation_pending) > 0) return;
        cohere_asr_trim_idle(g_model);
    });
}

// On g_engine_q only.
static bool open_model_on_engine_q(void) {
    if (g_model) return true;
    if (!g_model_dir.length) return false;
    g_model = cohere_asr_open(g_model_dir.fileSystemRepresentation);
    if (!g_model) return false;
    // Build the Metal pipelines before the first dictation.
    float *tone = malloc(MW_SAMPLE_RATE * sizeof(float));
    if (tone) {
        for (size_t i = 0; i < MW_SAMPLE_RATE; i++) tone[i] = 0.01f * sinf((float)i * 0.0864f);
        CohereAsrOptions options = {kLanguage, "clean", 1};
        char *out = NULL;
        cohere_asr_transcribe(g_model, tone, MW_SAMPLE_RATE, &options, &out);
        cohere_asr_free_text(out);
        free(tone);
    }
    return true;
}

static bool has_speech(const float *pcm, size_t count) {
    if (!pcm || count < kMinSpeechSamples) return false;
    float peak = 0.0f;
    vDSP_maxmgv(pcm, 1, &peak, (vDSP_Length)count);
    return peak >= kSpeechPeakMin;
}

void mw_transcribe_init(void) {
    if (g_engine_q) return;
    dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
    g_engine_q = dispatch_queue_create("macwispr.engine", attr);
}

void mw_transcribe_shutdown(void) {
    atomic_store(&g_shutting_down, true);
    g_cancel_partial = 1;
    g_bg_preempt = 1;
    pthread_mutex_lock(&g_prio_mu);
    pthread_cond_broadcast(&g_prio_cv);
    pthread_mutex_unlock(&g_prio_mu);
}

void mw_load(const uint8_t *dir, uint64_t n) {
    mw_transcribe_init();
    NSString *path = (dir && n > 0)
        ? ([[NSString alloc] initWithBytes:dir length:(NSUInteger)n encoding:NSUTF8StringEncoding] ?: @"")
        : @"";
    dispatch_async(g_engine_q, ^{
        g_model_dir = path;
        CFAbsoluteTime t = CFAbsoluteTimeGetCurrent();
        if (!open_model_on_engine_q()) {
            const char *err = cohere_asr_last_error();
            mw_host_post_utf8(MW_EV_LOAD_FAILED, err, err ? strlen(err) : 0, 0);
            return;
        }
        const char *backend = cohere_asr_backend_name(g_model);
        mw_host_post_utf8(MW_EV_READY, backend, backend ? strlen(backend) : 0,
                          (CFAbsoluteTimeGetCurrent() - t) * 1000.0);
        free_when_idle();
        dispatch_async(dispatch_get_main_queue(), ^{ mw_host_rehearse_if_fake(); });
    });
}

void mw_transcribe_on_record_start(uint64_t take) {
    mw_transcribe_init();
    atomic_store(&g_live_dictation_take, take);
    g_bg_preempt = 1; // preempt any running background meeting part immediately
    prio_dictation_begin();
    dispatch_async(g_engine_q, ^{
        if (open_model_on_engine_q()) cohere_asr_warm(g_model);
        prio_dictation_end();
    });
}

void mw_transcribe_prepare_final(uint64_t take) {
    atomic_store(&g_want_final_take, take);
    g_cancel_partial = 1;
    g_bg_preempt = 1;
}

void mw_transcribe_cancel_dictation(void) {
    g_cancel_partial = 1;
    mw_transcribe_wake_bg();
}

void mw_transcribe_wake_bg(void) {
    if (atomic_load_explicit(&g_dictation_pending, memory_order_acquire) == 0 && !mw_audio_is_capturing()) {
        g_bg_preempt = 0;
        pthread_mutex_lock(&g_prio_mu);
        pthread_cond_broadcast(&g_prio_cv);
        pthread_mutex_unlock(&g_prio_mu);
    }
}

void mw_transcribe_partial_buf(float *pcm, size_t count, uint64_t take) {
    if (!pcm || count == 0) { free(pcm); return; }
    if (atomic_exchange(&g_partial_busy, true)) { free(pcm); return; }
    mw_transcribe_init();
    prio_dictation_begin();
    dispatch_async(g_engine_q, ^{
        if (take != atomic_load(&g_live_dictation_take) ||
            atomic_load(&g_want_final_take) == take ||
            mw_audio_is_take_cancelled(take) ||
            atomic_load(&g_shutting_down)) {
            atomic_store(&g_partial_busy, false);
            free(pcm);
            prio_dictation_end();
            return;
        }
        CFAbsoluteTime t = CFAbsoluteTimeGetCurrent();
        NSString *text = @"";
        bool cancelled = false;
        if (has_speech(pcm, count) && open_model_on_engine_q()) {
            g_cancel_partial = 0;
            if (take != atomic_load(&g_live_dictation_take) ||
                atomic_load(&g_want_final_take) == take ||
                mw_audio_is_take_cancelled(take)) {
                g_cancel_partial = 1;
                cancelled = true;
            } else {
                CohereAsrOptions options = {kLanguage, "clean", 1};
                char *out = NULL;
                cohere_asr_set_cancel_flag(g_model, &g_cancel_partial);
                int trc = cohere_asr_transcribe(g_model, pcm, count, &options, &out);
                cohere_asr_set_cancel_flag(g_model, NULL);
                if (trc == 5) cancelled = true;
                else if (trc == 0 && out) text = @(out) ?: @"";
                cohere_asr_free_text(out);
            }
        }
        free(pcm);
        free_when_idle();
        atomic_store(&g_partial_busy, false);
        prio_dictation_end();

        if (cancelled || take != atomic_load(&g_live_dictation_take) ||
            atomic_load(&g_want_final_take) == take || mw_audio_is_take_cancelled(take)) return;
        text = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        const char *u = text.UTF8String ?: "";
        mw_host_post_utf8(MW_EV_PARTIAL, u, strlen(u), (CFAbsoluteTimeGetCurrent() - t) * 1000.0);
    });
}

// Dictation final path: parts of up to 30 s that end at a pause, or overlap by 2 s where nobody paused, as one text.
void mw_transcribe_final_ring(MWSampleRing *ring, uint64_t take) {
    if (!ring) return;
    mw_transcribe_init();
    prio_dictation_begin();
    dispatch_async(g_engine_q, ^{
        @autoreleasepool {
            if (mw_audio_is_take_cancelled(take) || atomic_load(&g_shutting_down)) {
                mw_ring_release(ring);
                prio_dictation_end();
                return;
            }
            CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
            size_t total = mw_ring_count(ring);
            NSString *acc = @"";
            NSString *error = nil;

            if (total >= kMinSpeechSamples) {
                size_t buf_cap = total < MW_CHUNK_WINDOW_SAMPLES ? total : MW_CHUNK_WINDOW_SAMPLES;
                float *chunk = buf_cap ? malloc(buf_cap * sizeof(float)) : NULL;

                if (!chunk) {
                    error = @"out of memory";
                } else if (!open_model_on_engine_q()) {
                    error = @(cohere_asr_last_error());
                } else {
                    CohereAsrOptions options = {kLanguage, "clean", 1};
                    cohere_asr_set_cancel_flag(g_model, NULL);
                    bool overlaps = false; // this part begins with the last 2 s of the one before
                    for (size_t start = 0, next = 0; start < total; start = next) {
                        if (mw_audio_is_take_cancelled(take) || atomic_load(&g_shutting_down)) break;
                        size_t want = MIN(total - start, (size_t)MW_CHUNK_WINDOW_SAMPLES);
                        size_t got = mw_ring_read_range(ring, start, want, chunk);
                        bool overlapped = overlaps;
                        overlaps = false;
                        next = total;
                        if (start + want < total) {
                            size_t cut = got == want ? mw_pause_cut(chunk, got) : 0;
                            if (cut) got = cut;
                            else overlaps = true;
                            next = start + (cut ? cut : want - MW_CHUNK_OVERLAP_SAMPLES);
                        }
                        if (!has_speech(chunk, got)) continue;
                        char *out = NULL;
                        int trc = cohere_asr_transcribe(g_model, chunk, got, &options, &out);
                        if (trc != 0) {
                            error = @(cohere_asr_last_error());
                            cohere_asr_free_text(out);
                            break;
                        }
                        if (out) {
                            NSString *piece = [NSString stringWithUTF8String:out] ?: @"";
                            if (overlapped) acc = stitch_append_ns(acc, piece);
                            else if (piece.length) acc = acc.length ? [NSString stringWithFormat:@"%@ %@", acc, [piece stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]] : piece;
                        }
                        cohere_asr_free_text(out);
                    }
                }
                free(chunk);
            }

            mw_ring_release(ring);
            free_when_idle();
            prio_dictation_end();

            if (mw_audio_is_take_cancelled(take) || atomic_load(&g_shutting_down)) return;
            if (error) {
                const char *e = error.UTF8String ?: "transcription failed";
                mw_host_post_utf8(MW_EV_FAILED, e, strlen(e), 0);
                return;
            }
            acc = [acc stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            const char *u = acc.UTF8String ?: "";
            mw_host_post_utf8(MW_EV_FINAL, u, strlen(u), (CFAbsoluteTimeGetCurrent() - t0) * 1000.0);
        }
    });
}

// =============================================================================
// 4. Shared C API for Meetings & Long Audio: mw_transcribe() + mw_free_text()
// =============================================================================

void mw_free_text(char *text) {
    free(text);
}

int32_t mw_transcribe(const float *samples,
                      size_t sample_count,
                      const char *wav_path,
                      const char *language,
                      const volatile int *cancel_flag,
                      mw_transcribe_part_fn on_part,
                      mw_transcribe_progress_fn progress,
                      void *callback_ctx,
                      char **out_text) {
    if (out_text) *out_text = NULL;
    if (!on_part && !out_text) return 1;
    if (!samples && (!wav_path || !*wav_path)) return 1;
    if (cancel_flag && *cancel_flag) return 5;
    mw_transcribe_init();

    // Serialize background callers outside g_engine_q so dictation always cuts straight to the front.
    pthread_mutex_lock(&g_bg_serial_mu);

    MWWavStream wav;
    memset(&wav, 0, sizeof(wav));
    wav.fd = -1;
    size_t total = 0;
    if (samples) {
        total = sample_count;
    } else {
        if (wav_stream_open(&wav, wav_path) != 0) {
            pthread_mutex_unlock(&g_bg_serial_mu);
            return 2;
        }
        total = wav.total_16k_samples;
    }

    if (total < kMinSpeechSamples) {
        wav_stream_close(&wav);
        pthread_mutex_unlock(&g_bg_serial_mu);
        if (progress) progress(1.0, callback_ctx);
        if (out_text) {
            *out_text = strdup("");
            if (!*out_text) return 4;
        }
        return 0;
    }

    // Plan parts:
    // - on_part != NULL (Meetings): pause-cut non-overlapping regions <= 24 s (exact 1.4.0 MeetingSegmenter).
    // - on_part == NULL (Joined): overlapping 30 s / 2 s windows stitched via TranscriptStitch.
    const bool pause_cut = (on_part != NULL);
    MWChunkWindow *wins = NULL;
    size_t n_win = 0;
    if (pause_cut) {
        int32_t s_rc = compute_meeting_regions(samples, samples ? NULL : &wav, total, cancel_flag, &wins, &n_win);
        if (s_rc != 0) {
            wav_stream_close(&wav);
            pthread_mutex_unlock(&g_bg_serial_mu);
            return s_rc;
        }
        if (n_win == 0) {
            wav_stream_close(&wav);
            pthread_mutex_unlock(&g_bg_serial_mu);
            if (progress) progress(1.0, callback_ctx);
            if (out_text) {
                *out_text = strdup("");
                if (!*out_text) return 4;
            }
            return 0;
        }
    } else {
        n_win = mw_plan_windows(total, MW_CHUNK_WINDOW_SAMPLES, MW_CHUNK_OVERLAP_SAMPLES, NULL, 0);
        wins = n_win ? calloc(n_win, sizeof(MWChunkWindow)) : NULL;
        if (!wins) {
            wav_stream_close(&wav);
            pthread_mutex_unlock(&g_bg_serial_mu);
            return 4;
        }
        mw_plan_windows(total, MW_CHUNK_WINDOW_SAMPLES, MW_CHUNK_OVERLAP_SAMPLES, wins, n_win);
    }

    // Allocate ONE reusable window buffer bounded by the largest part (<= 24 s or <= 30 s = <= 1.83 MB).
    size_t max_part = 0;
    for (size_t i = 0; i < n_win; i++) {
        size_t len = wins[i].end - wins[i].start;
        if (len > max_part) max_part = len;
    }
    float *chunk = (!samples && max_part > 0) ? malloc(max_part * sizeof(float)) : NULL;
    if (!samples && max_part > 0 && !chunk) {
        free(wins);
        wav_stream_close(&wav);
        pthread_mutex_unlock(&g_bg_serial_mu);
        return 4;
    }

    const char *lang = (language && *language) ? language : kLanguage;
    NSMutableString *joined_parts = (pause_cut && out_text) ? [NSMutableString new] : nil;
    NSString *stitched = (!pause_cut && out_text) ? @"" : nil;
    int32_t rc = 0;

    if (progress) progress(0.0, callback_ctx);

    for (size_t wi = 0; wi < n_win; ) {
        if (!bg_wait_for_dictation(cancel_flag)) { rc = 5; break; }

        size_t w_start = wins[wi].start;
        size_t w_count = wins[wi].end - wins[wi].start;
        const float *w_ptr = NULL;
        size_t w_got = 0;
        if (samples) {
            w_ptr = samples + w_start;
            w_got = w_count;
        } else {
            bool io_err = false;
            w_got = wav_stream_read_16k(&wav, w_start, w_count, chunk, &io_err);
            if (io_err || (w_count > 0 && w_got == 0)) {
                rc = 2; // Report WAV read failure (never silently drop a part).
                break;
            }
            w_ptr = chunk;
        }

        if (!has_speech(w_ptr, w_got)) {
            wi++;
            if (progress) progress((double)wi / (double)n_win, callback_ctx);
            continue;
        }

        __block int32_t win_rc = 0;
        __block bool preempted = false;
        __block char *win_out = NULL;
        dispatch_sync(g_engine_q, ^{
            if (atomic_load(&g_shutting_down) || (cancel_flag && *cancel_flag)) {
                win_rc = 5;
                return;
            }
            if (bg_should_yield()) {
                preempted = true;
                return;
            }
            if (!open_model_on_engine_q()) {
                win_rc = 1;
                return;
            }
            g_bg_preempt = 0;
            if (bg_should_yield()) {
                g_bg_preempt = 1;
                preempted = true;
                return;
            }
            CohereAsrOptions options = {lang, "clean", 1};
            // Preempt this part cleanly within ~1.5 ms if a dictation starts/releases mid-decode.
            cohere_asr_set_cancel_flag(g_model, &g_bg_preempt);
            int trc = cohere_asr_transcribe(g_model, w_ptr, w_got, &options, &win_out);
            cohere_asr_set_cancel_flag(g_model, NULL);
            if (trc == 5) {
                cohere_asr_free_text(win_out);
                win_out = NULL;
                preempted = true;
            } else if (trc != 0) {
                cohere_asr_free_text(win_out);
                win_out = NULL;
                win_rc = 3; // Report failed part so Retry works.
            }
            free_when_idle();
        });

        if (cancel_flag && *cancel_flag) {
            cohere_asr_free_text(win_out);
            rc = 5;
            break;
        }
        if (preempted) {
            // Dictation took priority: retry this exact part once dictation finishes.
            continue;
        }
        if (win_rc != 0) {
            cohere_asr_free_text(win_out);
            rc = win_rc;
            break;
        }

        // Back on the caller's thread (outside g_engine_q): deliver part & progress callbacks.
        if (win_out) {
            @autoreleasepool {
                NSString *piece = [[NSString stringWithUTF8String:win_out]
                    stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] ?: @"";
                if (piece.length > 0) {
                    if (on_part) {
                        const char *u = piece.UTF8String ?: "";
                        on_part(w_start, w_start + w_got, u, callback_ctx);
                    }
                    if (joined_parts) {
                        if (joined_parts.length > 0) [joined_parts appendString:@" "];
                        [joined_parts appendString:piece];
                    } else if (stitched) {
                        stitched = (n_win == 1) ? piece : stitch_append_ns(stitched, piece);
                    }
                }
            }
            cohere_asr_free_text(win_out);
        }
        wi++;
        if (progress) progress((double)wi / (double)n_win, callback_ctx);
    }

    free(chunk);
    free(wins);
    wav_stream_close(&wav);
    pthread_mutex_unlock(&g_bg_serial_mu);

    if (rc != 0) return rc;
    if (out_text) {
        @autoreleasepool {
            NSString *final_s = joined_parts ?: stitched ?: @"";
            final_s = [final_s stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            const char *u = final_s.UTF8String ?: "";
            *out_text = strdup(u);
            if (!*out_text) return 4;
        }
    }
    return 0;
}
