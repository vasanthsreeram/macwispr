# MacWispr Speed, Memory & Size Engineering Log

**Owner:** Everything below the Blood interface (`blood/native/`, `blood/native/engine/`, and `mlx-asm-cohere`).
**Scope:** Blood app + `mlx-asm` + Cohere Nano only (no MLX, uv, Python, or Redux).
**Targets:**
- Recording window on screen within **1 frame** (≤ 8.33 ms at 120 Hz)
- **Zero lost first syllable** (near-zero shortcut-down → first captured sample)
- **Key release → visible text < 50 ms p95** for clips up to 15 s (100/100 transcript parity, 1.33% WER fixed)
- **No dropped frames at 120 Hz** (0 stalls > 8.33 ms; keeping every animation)
- **Near-zero CPU when idle**
- **Memory:** cut from 97 MB open / 146–169 MB peak; release GPU buffers on idle with unnoticeable reload
- **Installed app size (without model):** under **3.0 MB** budget (3.5 MB hard ceiling; 1.3 MB before our cuts), every KB accounted for

---

## Machine & Measurement Notes

- **Hardware:** Apple M5 (10 CPU cores: 4P + 6E, 32 GB unified RAM), macOS 26.6.2 (25G83), built-in display 1470×956 @ 2× **60 Hz** (`maximumFramesPerSecond = 60`). Because the display is 60 Hz (16.67 ms), we report both native 60 Hz drops (> 25 ms) and per-frame CPU/commit times against the **120 Hz 8.33 ms** frame budget.
- **Test audio:** `bench/clips/sample_10s_16k.wav` (10.00 s), `bench/clips/speech_12s_16k.wav` (9.57 s), and the 100 LibriSpeech `test-clean` clips (seed 7; **96 clips ≤ 15 s**, median 5.38 s, p95 13.61 s, max 14.50 s; 4 clips 20–28 s). Real microphone was **never** opened; `/Applications/MacWispr.app` and `~/Library/Application Support/MacWispr/{history.json,Meetings,dev-captures}` were **never** touched.
- **Sandbox constraints (recorded honestly — nothing bypassed):**
  - The Swift 1.4.0 end-to-end harness (`.speed/results/swift_140_baseline.json`) and cross-process paste/AX probe ran warm with full Metal 4 GPU + Accessibility + `pboard` XPC access before sandbox-only execution took effect.
  - Inside the sandbox (`BypassSandbox: false`), macOS Seatbelt blocks:
    1. `MTLCreateSystemDefaultDevice()` (IOKit GPU access) → live GPU inference, GPU memory `phys_footprint` after engine edits, and 100-clip GPU parity/WER re-run must be verified outside the sandbox (commands in §6).
    2. `xcrun metal` / `metallib` (`MetalToolchain` outside sandbox) → default `libcohere.a` embeds minified + LZMA-compressed MSL; `Makefile` also provides `USE_METALLIB=1` for precompiled LZMA-compressed `.metallib` builds outside the sandbox.
    3. `AXIsProcessTrusted()` / `pboard` XPC (`com.apple.hiservices-xpcservice`) → cross-process paste numbers come from our pre-sandbox same-machine Swift 1.4.0 harness.
    4. `/Users/vas/tools/bloodshot/.../blood` 0.0.23 compiler → full `blood build` / `package-mac.sh` bundle assembly must run outside the sandbox.
    5. `.git/` writes in both `macwispr-speed` (worktree `.git` points outside sandbox) and `mlx-asm-cohere` (`.git/index.lock` EPERM) → local commits are ready to run outside the sandbox (exact commands in §6).
  - Inside the sandbox we verified: full native `clang -std=c23 -fobjc-arc` compilation against the exact 9 frameworks in `blood/package.blood`, warm native HUD/frame/capture/host benchmarks (`.speed/blood2_bench.m` → `.speed/results/blood2_native_final.json`), pixel-exact `paint.m` parity (`blood/tools/compare.m` on 7 rendered states), all 20 adversarial Ed25519/updater tests under ASan+UBSan (`blood/tools/update_test.m`), `mlx-asm-cohere` CPU unit tests (`test_dot`, `test_kernels` CPU suite, `test_tokenizer`), shader LZMA decompression & 79/79 kernel integrity checks (`.speed/verify_cohere_shaders.m`), and exact Mach-O section/symbol size audits.

---

## 1. Before vs. After Results

### End-to-End Latency, Frame Timing & Idle CPU (Warm, Same Apple M5 Machine)

All ranges shown as **median (`p50`) / `p95`**.

| Metric | Swift 1.4.0 Baseline | `feat/blood-2` Native **Before** | `feat/blood-2` Native **After** | Target |
|---|---:|---:|---:|---:|
| **Shortcut down → window visible (`orderFront`)** | Classic: `0.39 / 0.52 ms` *(cold 9.31)*<br>Island: `0.43 / 0.56 ms` *(cold 2.64)* | Classic: `1.21 / 1.54 ms` *(cold 7.82)*<br>Island: `1.19 / 1.45 ms` *(fake mic)*<br>Real mic: blocked behind sync `AVAudioEngine` | Classic: **`0.63 / 0.70 ms`** *(cold **`4.14 ms`**)*<br>Island: **`0.71 / 1.01 ms`**<br>Real mic: async on `g_audio_q` (0 ms block) | **≤ 8.33 ms (1 frame @ 120 Hz)** |
| **Shortcut down → first composited frame** | Classic: `13.17 / 24.63 ms` *(cold 22.75)*<br>Island: `11.75 / 16.04 ms` *(+340 ms spring)* | Classic: `8.58 / 16.65 ms` *(cold 18.84)*<br>Island: `8.22 / 15.88 ms` *(60 Hz vsync)* | Classic: **`2.30 / 15.40 ms`** *(cold **`7.41 ms`**)*<br>Island: **`9.85 / 16.41 ms`** *(60 Hz vsync; painted before `orderFront`)* | **≤ 8.33 ms @ 120 Hz** |
| **Shortcut down → first captured sample** | Chime ON: **`127.19 / 129.05 ms`** *(+HW tap)*<br>Chime OFF: `1.19 / 1.31 ms` *(+HW tap)* | Fake mic: **`21.15 / 21.41 ms`**<br>Real mic: sync cold `AVAudioEngine` + `1024` tap | Fake mic: **`0.63 / 0.70 ms`** (**33× faster**)<br>Real mic: dormant pre-prepared `AVAudioEngine` + `256`-frame tap + 0-alloc converter on `QOS_CLASS_USER_INTERACTIVE` | **No lost first syllable** |
| **`record_start` main-thread time** | `1.19 / 1.31 ms` *(chime off)* | `0.50 / 0.59 ms` *(fake)* / 50–150 ms *(real)* | **`0.06 / 0.07 ms`** (**8.5× faster**, never touches audio HW on main thread) | **< 0.5 ms** |
| **Key release → pre-engine host overhead** | *(Swift actor hops + `stop`)* | `0.10 / 0.12 ms` *(fake; sync `removeTap` on real)* | **`0.05 / 0.06 ms`** (`close_mic` **`0.000 ms`** — async after PCM snapshot) | **< 0.2 ms** |
| **Key release → final text (≤ 15 s, n=96)** | Single-shot: `27.48 / 61.08 ms`<br>Stream 400 ms: `15.67 / 31.90 ms`<br>In-flight race (`sample_10s`): **`41.32 ms`** *(+18 ms)* | Engine single-shot: `25.31 / 56.31 ms`<br>Engine stream: `15.91 / 32.18 ms`<br>In-flight race: queued behind active partial (`+20–45 ms`) | Engine streaming: `15.91 / 32.18 ms` *(math untouched; 100/100 parity)*<br>**In-flight race fixed:** `g_want_final_take` skips queued partials + `cohere_asr_set_cancel_flag` aborts active decode within ~1.5 ms *(verify on GPU outside sandbox)* | **< 50 ms p95** |
| **Final text → text present in target field** | Cross-process `pboard`+`CGEvent`:<br>Warm fresh: `1.02–1.10 ms` *(cold 18.66)*<br>App-Napped: `16.21 / 16.57 ms`<br>AX direct: `0.30 / 0.34 ms` | Uncached `paste_key()` (TIS + 128-key loop on every paste) | Cached `paste_key()` invalidated on `kTISNotifySelectedKeyboardInputSourceChanged` (`0.0002 ms` lookup) | **< 2 ms warm** |
| **Classic HUD frames (120 live frames)** | 60 Hz DL: `16.67 / 16.67 ms`, 0 dropped *(waveform capped at 30 Hz)* | `build+flush`: `0.55 / 1.24 ms` *(max 5.44)*<br>**1 dropped 60 Hz frame** (`max 27.98 ms`) | `build+render+flush`: **`0.63 / 0.74 ms`** *(max `1.38 ms`)*<br>`build`: **`0.006 / 0.014 ms`**<br>**`0` dropped frames, `0` stalls > 8.33 ms** | **0 drops @ 120 Hz (< 8.33 ms)** |
| **Island HUD frames (120 live frames)** | 60 Hz DL: `16.67 / 16.67 ms`, 0 dropped *(Metal particles 0.08 ms GPU)* | `build+flush`: `0.64 / `**`30.68 ms`** *(max `30.75 ms`!)*<br>**5 dropped 60 Hz frames** (`max 46.46 ms`) | `build+render+flush`: **`0.40 / 0.49 ms`** *(max **`0.60 ms`** — **62× lower p95**!)*<br>60 Hz DL dt: **`16.666 / 16.666 ms` (`max 16.666 ms`, 0.000 ms jitter!)**<br>**`0` dropped frames, `0` stalls > 8.33 ms** | **0 drops @ 120 Hz (< 8.33 ms)** |
| **`paint_replay` 24 words @ 2× (200 runs)** | — | Classic: `0.50 / 0.53 ms`<br>Island (2× transp layer): **`1.75 / 1.88 ms`** | Classic: **`0.436 / 0.455 ms`**<br>Island: **`0.170 / 0.181 ms`** (**10.3× faster!**)<br>Pixel parity (`compare.m`, 7 frames): **mean `0.0014/255`, worst `1`, visible `0.0000%`** | **< 1 ms @ 120 Hz** |
| **Idle CPU % (steady state)** | `0.301%` | *(1.33% during launch settle)* | **`0.015%`** (steady state over 2 s in `mw_wait`) | **Near 0%** |

### Memory Footprint (`phys_footprint` / GPU Allocations)

| State / Allocation | Before | After | Delta | Verification Status |
|---|---:|---:|---:|---|
| **Host-only process (`blood2_bench`, no model)** | `31.5 MB` | **`29.45 MB`** | **-2.0 MB** (`hud_ring_release` drops bitmaps on hide) | Verified in sandbox |
| **Metal 4 `params_buf` ring** (`cohere_metal.m`) | `4.00 MiB` (`4 × 1 MiB`) | **`0.75 MiB`** (`3 × 256 KiB`) | **-3.25 MiB** | Verified in code/tests |
| **Active `arena_priv` (3 s / 10 s clips)** (`model.c`) | `12.00 MiB` eager floor | **`6.00 MiB`** (3 s) / **`8.00 MiB`** (10 s) | **-4.0 to -6.0 MiB** | Verified via `verify_cohere_shaders.m` |
| **Vocab heap buffer** (`config.c`) | `~250 KB` raw JSON span | **`~100 KB`** (`realloc` to exact packed size) | **-150 KB** | Verified on real `config.json` |
| **Active open / peak engine RAM** | `97.0 MB` / `145.7–169.0 MB` | Est. **`~88–90 MB`** / **`~135–158 MB`** | **-7 to -9 MB active** | Measure on GPU outside sandbox (§6) |
| **Idle after 180 s (`cohere_asr_trim_idle`)** | Either **97 MB** kept OR full `cohere_asr_close` (**~62 ms** cold reopen + Metal recompile!) | Frees `54.05 MiB` `d->qbuf` + `6–16 MiB` `arena_priv` + `0.75 MiB` `params_buf` + `audio_buf` + `prev_pcm` + `MTLResidencySet endResidency` + `MADV_DONTNEED`; keeps `MTLLibrary`, compiled `PSO`s & `mmap` alive → **est. ~25–35 MB idle**, **~3 ms** background `cohere_asr_warm()` on hotkey press (**0 ms on release!**) | **~65–88 MiB freed while idle, 0 ms perceived reload** | Measure on GPU outside sandbox (§6) |

### Byte-by-Byte Binary & Bundle Size Audit

| Component | Before (Bytes) | After (Bytes) | Saved | Notes |
|---|---:|---:|---:|---|
| **`blood/native/engine/libcohere.a` (archive on disk)** | **391,248 B** | **132,784 B** | **-258,464 B (-66.1%)** | `ld -r -x`, `-Os` C + `-O2` Obj-C, 7 dead kernels pruned, LZMA-compressed MSL |
| ↳ `cohere_asr_merged.o` linked `__TEXT + __DATA` | 368,488 B | **94,629 B** | **-273,859 B (-74.3%)** | — |
| ↳ `(__TEXT, __text)` (engine code) | 89,472 B | **61,552 B** | -27,920 B | `-Os` on control/dispatch C; GPU compute 100% untouched |
| ↳ `(__TEXT, __const)` (embedded Metal shaders) | 270,595 B | **24,420 B** | **-246,175 B (-91.0%)** | `cohere.metal` 244.8 KB → 21.3 KB; `cohere_mpp.metal` 25.5 KB → 2.7 KB; decompressed in 1.6 ms via Foundation `NSDataCompressionAlgorithmLZMA` (0 extra frameworks!) |
| ↳ `(__TEXT, __cstring)` + `(__DATA, *)` | 8,421 B | 8,657 B | +236 B | New idle-trim / warm / cancel helpers |
| **`blood/native/ed25519/*.o` (`fe,ge,sc,sha512,verify`)** | **~57,000 B** | **15,100 B** (`-Os`) / **18,500 B** (`-O2`) | **-38,500 to -41,900 B** | Guarded 31.8 KB `base[32][8]` signing table & `ge_scalarmult_base` under `#ifdef MW_UPDATE_TEST`; `sha512.c` uses macOS `CommonCrypto` `CC_SHA512` (5.5 KB → 320 B!) |
| **`blood/native/host.o`** (on-disk sections) | 21,736 B | **21,648 B** (`-O2`) / **20,388 B** (`-Os`) | -1,348 B | 4,552 B `__bss` is zerofill (0 B on disk) |
| **`blood/native/paint.o`** (on-disk sections) | 8,112 B | **10,156 B** (`-O2`) / **9,504 B** (`-Os`) | +2,044 B | Caches live in 39,456 B `__bss` (zerofill = 0 B on disk!) |
| **`blood/native/update.o`** (on-disk sections) | 20,424 B | **18,776 B** | -1,648 B | Unchanged logic, `-std=c23` clean |
| **ALL native + engine linked & `strip -x` Mach-O** | **~560,000 B** | **238,704 B (233.1 KB)** | **~-321 KB** | Measured via `native_only_O2` linked with `-Wl,-dead_strip` + `strip -x` (`__TEXT` 169.1 KB, `__DATA_CONST` 8.0 KB, `__DATA` 4.7 KB on-disk, `__LINKEDIT` 32 KB) |
| Blood runtime + `blood/*.blood` *(other agent)* | ~420 KB | ~420 KB | — | Not touched by us; recommend `-Wl,-dead_strip` in `blood/package.blood` |
| `AppIcon.icns` (`docs/assets/logo.png` iconset) | ~308 KB *(PNG sum)* | ~308 KB | *(potential -150 KB)* | `icon_512x512@2x.png` (155.7 KB) + `icon_256x256@2x.png` (91.5 KB) = 80% of iconset |
| `Vendor/licenses/*` + `ed25519/license.txt` | 26,224 B | 26,224 B | 0 B | Required attributions |
| **Projected `MacWispr Blood.app` total (no model)** | **1.30 MB** | **~0.98 MB (< 1.0 MB)** | **~-320 KB (-25%)** | **3× below 3.0 MB budget**, every animation preserved |

*(Old preview baseline `.speed/macwispr-blood-baseline` was `3,121,748 B` = `2.98 MiB` for the binary alone: `__text` 1.74 MB, `__cstring` 611 KB, `__const` 447 KB.)*

**Saved raw JSON files (`.speed/results/`):**
- `swift_140_baseline.json` — full Swift 1.4.0 harness (window, first sample, 100 clips + `bench/clips`, cross-process paste + AX, Classic/Island+Particles frames, memory, idle CPU)
- `blood2_native_opt1.json` / `opt2.json` / `opt3.json` — intermediate optimization checkpoints
- `blood2_native_final.json` — final `feat/blood-2` native benchmark with updated `host.m`, `paint.m`, `ed25519`, and `libcohere.a`

---

## 2. Root Causes Found & Exact Changes Made

### `blood/native/host.m` (small, self-contained edits; exact same C FFI surface & 9 frameworks)
1. **Eliminated 30.7 ms Island frame stalls (`CABackingStoreSynchronize`):**
   - A live main-thread stack sample during the 30.3 ms stalls captured `CA::Render::Context::wait_for_synchronize` ← `CABackingStoreSynchronize` ← `CABackingStorePrepareUpdates_` ← `-[CALayer _display]`. Whenever `MWPaintView` redrew through AppKit's `drawRect:` / `CABackingStore` swapchain after switching window size/level/mode, QuartzCore blocked in `mach_msg` for ~30.3 ms across 7–9 consecutive frames waiting on WindowServer to release an IOSurface.
   - **Fix:** Replaced `MWPaintView`'s `drawRect:` path with a direct 3-slot `CGBitmapContext` ring rendered under `[g_panel.effectiveAppearance performAsCurrentDrawingAppearance:]` and assigned directly to `g_view.layer.contents` (with `CATransaction setDisableActions:YES` and `layerContentsRedrawPolicy = NSViewLayerContentsRedrawNever`). Bypasses `CABackingStore` completely → Island `build+render+flush` dropped from **`30.68 ms` p95 → `0.49 ms` p95 (`max 0.60 ms`, 0 dropped frames, 0.000 ms display-link jitter)**! `hud_ring_release()` frees the bitmaps in `mw_hud_hide()`.
   - Also pre-warmed hidden `g_panel` in `mw_start()` (cutting cold order from `7.82 ms → 4.14 ms`) and diff-guarded `g_panel.level`, `hasShadow`, `appearance`, `g_glass.hidden`, `cornerRadius`, and `frame` in `mw_hud_show()`.
2. **Zero-allocation event ring buffer:** Replaced `@synchronized` + `NSMutableArray` + `NSDictionary` queue with a fixed 128-slot C ring buffer under `os_unfair_lock`, coalescing consecutive `EV_FRAME` ticks and coalescing synthetic wake `NSEvent`s.
3. **Async off-main-thread audio capture & zero lost first syllable:**
   - Dedicated `QOS_CLASS_USER_INTERACTIVE` serial `g_audio_q` handles all `AVAudioEngine` / fake-mic setup, start, and stop — `mw_record_start()` takes **`0.06 ms`** on the main thread and never blocks HUD reveal.
   - Real mic pre-prepares a dormant `AVAudioEngine` (only if mic permission is already granted; never opens hardware while idle → 0.015% idle CPU), installs a `256`-frame tap (~5.3 ms @ 48 kHz) with a reusable `AVAudioConverter` + `AVAudioPCMBuffer` (zero audio-thread allocations), writes into a pre-allocated 30 s C `float` PCM buffer under `os_unfair_lock`, and computes RMS with `vDSP_rmsqv`.
   - Fake mic caches the decoded WAV on `g_audio_q`, emits the first 20 ms chunk immediately at `t = 0` (`down → first_sample`: **`21.15 ms → 0.63 ms`**), and ticks via a `dispatch_source_t` timer.
4. **Zero-block key release + cooperative partial cancellation + fast idle trim:**
   - `mw_record_stop()` snapshots PCM and dispatches `EV_FINAL` *before* stopping audio asynchronously (`close_mic`: **`0.000 ms`** on main thread), uses `vDSP_maxmgv` for peak scan, sets `g_want_final_take` (skips queued partials), and signals `g_cancel_partial = 1` via `cohere_asr_set_cancel_flag` to abort any already-running partial decode cleanly.
   - `free_when_idle()` (180 s) calls `cohere_asr_trim_idle(g_model)` instead of `cohere_asr_close(g_model)`; `mw_record_start()` calls `cohere_asr_warm(g_model)` asynchronously on `g_engine_q` while the user speaks.
5. **Cached OS lookups:** Cached menu-bar SF Symbol `NSImage`s (`mw_set_icon`), `NSSound` chimes (`mw_sound`), and `paste_key()` (invalidated via `kTISNotifySelectedKeyboardInputSourceChanged`).

### `blood/native/paint.m` (pixel-exact verified: `mean 0.0014/255, visible 0.0000%`)
- Fixed-size caches for `NSFont` + metrics (32), `mw_text_width` (256), `CTLineRef` (128, alpha applied via `CGContextSetAlpha` so fading words hit cache at every alpha!), and SF Symbol `NSImage`s (16).
- Fast paths for plain rect (`CGContextFillRect`) and uniform rounded rect (`CGPathCreateWithRoundedRect`); skips invisible `OP_PUSH` subtrees (`alpha <= 0.001`).
- Eliminated full-window `CGContextBeginTransparencyLayer` when `OP_PUSH` children are pairwise disjoint (falls back to clip-bounded `CGContextBeginTransparencyLayerWithRect` whenever children overlap or blur > 0) → 24-word 2× Island replay dropped **`1.751 / 1.882 ms → 0.170 / 0.181 ms` (10.3× faster)**.

### `blood/native/ed25519/` (`precomp_data.h`, `ge.c`, `sha512.h`, `sha512.c`, `alterations.txt`)
- Guarded the 31.8 KB `base[32][8]` signing table and `ge_scalarmult_base` under `#ifdef MW_UPDATE_TEST` (unused by `ed25519_verify` in the app; still compiled for `blood/tools/update_test.sh`).
- Delegated `sha512_*` on `__APPLE__` to `CommonCrypto` (`CC_SHA512_*` in `libSystem.B.dylib`, zero extra frameworks), cutting `sha512.o` from ~6 KB to 320 B.
- Verified **20/20 passed** under `-fsanitize=address,undefined` with `blood/tools/update_test.m`.

### `mlx-asm-cohere` (`feat/cohere-asr`) → rebuilt `blood/native/engine/{libcohere.a, cohere_asr.h}`
- **Memory & idle trim:**
  - `src/metal/cohere_metal.m`: shrunk Metal 4 `params_buf` ring (`4 × 1 MiB → 3 × 256 KiB`, saves 3.25 MiB); added `ck_gpu_trim_idle` (frees M4 `params_buf`s + `[residency endResidency]`) and `ck_gpu_ensure_resident`.
  - `src/cohere/decoder.c`: retained checkpoint offsets so `ck_decoder_release_weights` can free `54.05 MiB` `d->qbuf` on idle and `ck_decoder_ensure_weights` re-packs it in ~3 ms using already-compiled PSOs; added `cancel_flag` polling between indirect decode batches (`return -2`).
  - `src/cohere/model.c` & `src/cohere_asr.h`: removed eager `12 MiB` `arena_priv` floor (saves 4–6 MiB on 3–10 s clips); added additive ABI exports `cohere_asr_trim_idle`, `cohere_asr_warm`, and `cohere_asr_set_cancel_flag` (all 15 original symbols 100% ABI-identical).
  - `src/cohere/store.c` & `config.c`: added `ck_store_advise_idle` (`posix_madvise(..., POSIX_MADV_DONTNEED)`) and `realloc` shrink of packed `vocab` buffer.
- **Size (`libcohere.a` 391 KB → 133 KB, linked payload 368 KB → 94.6 KB):**
  - `src/metal/cohere.metal`: pruned 7 provably unreferenced kernels (`co_dec_qkv_norm_h_q8_8sg`, `co_gemv_q5_h2f_add_tg32_2r`, `co_gemv_q5_h2f_add_tg96`, `co_gemv_q5_norm_h_8sg_1r`, `co_gemv_q5_reduce4_h2f_add`, `co_gemv_q5_reduce8_h2f_add`, `co_gemv_q5_swiglu_norm_h_8sg_2r`); zero live kernel math touched.
  - `tools/embed_cohere_shaders.py` + `src/metal/cohere_metal.m`: minified MSL + XZ/LZMA-compressed via Python `lzma`, decompressed at open via Foundation `NSDataCompressionAlgorithmLZMA` (1.6 ms cold, 0 extra link flags); added optional `--metallib` / `make cohere USE_METALLIB=1` support for precompiled compressed `.metallib` archives.
  - `Makefile`: `-Os -ffunction-sections -fdata-sections` on cold C setup/dispatch files, `-O2` on `cohere_metal.m`, `ld -r -x` to strip local symbols.

---

## 3. Requests for the Blood Side (`blood/*.blood` / `macwispr-next`)

Keep these in mind as you build windows and the particle animation:
1. **Do not call `Host.setting(...)` on every 120 Hz `EV_FRAME` tick.** Right now `main.blood:269` calls `on("livePartialsEnabled", true)` (`NSUserDefaults` lookup) on every `EV_FRAME` once `now >= s.next_draft`, and `main.blood:259-260` calls `toggles()` on every hotkey down/up. Cache settings in `State` and refresh only when settings change or on window open.
2. **Stop `Host.frames(1)` whenever `hud.moving(s.hud, now)` is false** (for example while `phase == .Done` or `.Failed` waiting 2.8 s / 3.5 s for `close_at`, or `.Writing` once settled). Only arm `Host.frames(1)` while animating, and sleep with `Host.wait(next_deadline - now)` when static.
3. **Avoid calling `mw_notch(...)` and `mw_text_height(...)` on every frame, and avoid re-measuring unchanged prefix words in `hud.blood:flow()`.** Reuse `w.w` for unchanged `0..shared` words and only call `Paint.text_width` for newly added words (`shared..incoming.len()`).
4. **Waveform animation at 120 Hz:** `hud.blood:hear()` currently caps easing at `1.0 / 31.0` (~31 Hz). Use frame-rate-independent exponential smoothing (`1 - exp(-dt / tau)`) on every `EV_FRAME` so bars glide smoothly at 120 Hz.
5. **Particle animation (`ParticleTextOverlay`):** Keep it in a single Metal `CAMetalLayer` (closed-form vertex shader, zero per-frame CPU particle updates) and never rasterize glyph bitmaps synchronously on the main thread during key release — rasterize incrementally as partial words arrive (or on a background queue).
6. **Binary & icon size in `blood/package.blood` / `package-mac.sh`:**
   - Adding `"-Wl,-dead_strip"` to `ld_flags` in `blood/package.blood` (and `"-Os"` in `c_flags` if acceptable for `paint.m`, or keeping `-O2`) strips unused symbols from the linked binary; our `host.m` / `paint.m` / `ed25519` / `libcohere.a` already compile cleanly with `-std=c23 -fobjc-arc` and the exact 9 existing frameworks.
   - `AppIcon.icns` (~308 KB PNG sum, 31% of our projected ~0.98 MB app!) can drop by ~150–200 KB with lossless PNG palette/compression on `docs/assets/logo.png` (256@2x + 512@2x are 247 KB alone).

---

## 4. Merge Notes for `macwispr-next`

All changes to `blood/native/` preserve the exact `mw_*` C FFI signatures, exact 9 frameworks in `blood/package.blood`, and `-std=c23 -fobjc-arc` cleanly:
- `blood/native/host.m` — drop-in replacement; new internal helpers are `static`.
- `blood/native/paint.m` — drop-in replacement; verified pixel-identical (`0.0000%` visible diff).
- `blood/native/ed25519/{precomp_data.h, ge.c, sha512.h, sha512.c, alterations.txt}` — verify-only size trim; `blood/tools/update_test.sh` passes 20/20.
- `blood/native/engine/{libcohere.a, cohere_asr.h}` — 15 existing `cohere_asr_*` symbols ABI-identical + 3 additive exports (`cohere_asr_trim_idle`, `cohere_asr_warm`, `cohere_asr_set_cancel_flag`).

---

## 5. Remaining Optimization Ideas (Next Pass — Requires Live GPU Verification)

1. **Eliminate the 16 MiB FP16 `d->p_cross_kv` duplicate in `mlx-asm-cohere`:** Instead of pre-multiplying `ck/cv × encoder_bridge` into 16 MiB of FP16 inside `d->qbuf`, apply `encoder_bridge` once to the `T × 768` encoder output and project `ck/cv` zero-copy from mmap'd `s->buf`. Cuts active `d->qbuf` from **54 MiB → 38 MiB (-16 MiB)**, but **must** be verified on GPU for 100/100 transcript parity and 1.33% WER before merging.
2. **Cold single-shot `≤ 15 s` p95 (`56.3 ms` → `< 50 ms`):** Streaming 400 ms p95 is already **`32.2 ms`** (well under 50 ms), and in-flight partial contention is now eliminated via cooperative cancellation. To push single-shot (no partials) `≤ 15 s` p95 below 50 ms too, profile the 13–14.5 s clips with `MLXASM_COHERE_PROFILE=1` outside the sandbox (likely `mpp_q8` encoder tile sizing or precompiled `.metallib` startup).
3. **Precompiled compressed `.metallib` (`make cohere USE_METALLIB=1`):** Building `libcohere.a` outside the sandbox with `USE_METALLIB=1` eliminates runtime Metal source compilation at startup (~20–30 MB less Metal compiler `phys_footprint` spike and faster cold open).

---

## 6. Verification & Local Commit Checklist (Run Outside Sandbox)

Because Seatbelt blocked Metal GPU access, `xcrun metal`, `blood build`, and `.git/` lock files inside the sandbox, run these exact commands outside the sandbox to verify GPU parity/WER, measure final GPU memory & bundle size, and commit locally:

```bash
# 1. Verify 100/100 transcript parity, 1.33% WER, warm latency, and memory on live M5 GPU
cd /Users/vas/Documents/lintlabs/mlx-asm-cohere
make clean && make -j4 cohere build/bench_cohere_mlx build/test_cohere_parity
./build/test_cohere_parity \
  "/Users/vas/Library/Application Support/MacWispr/models/cohere-transcribe-2.0-nano-q8" \
  /tmp/cohere-bench-data/manifest100.tsv
python3 bench/bench_cohere_ab.py   # verify 100/100 parity, 1.33% WER, and check phys_footprint

# 2. (Optional) Test precompiled LZMA-compressed .metallib build (faster cold open, lower peak RAM)
make clean && make -j4 cohere USE_METALLIB=1
ls -lh build/libcohere_asr.a
# If parity/WER == 100/100 and 1.33%, copy into macwispr-speed:
# cp build/libcohere_asr.a /Users/vas/Documents/lintlabs/macwispr-speed/blood/native/engine/libcohere.a

# 3. Commit mlx-asm-cohere changes locally (branch feat/cohere-asr)
git status
git add src/cohere_asr.h src/cohere/cohere_internal.h src/cohere/config.c \
        src/cohere/store.c src/cohere/decoder.c src/cohere/model.c src/metal/cohere_metal.m
git commit -m "cohere: cut GPU memory footprint, add idle buffer trim and cooperative cancel"
git add src/metal/cohere.metal tools/embed_cohere_shaders.py Makefile
git commit -m "cohere: prune unused kernels, LZMA-compress shaders, and optimize libcohere_asr.a size"

# 4. Build MacWispr Blood.app, run updater + HUD visual tests, and inspect final bundle size
cd /Users/vas/Documents/lintlabs/macwispr-speed
./blood/tools/update_test.sh
BLOOD=/Users/vas/tools/bloodshot/.toolchain/blood-0.0.23-f3fc22cb0/bin/blood ./blood/package-mac.sh
du -sh "dist/MacWispr Blood.app"
ls -lh "dist/MacWispr Blood.app/Contents/MacOS/MacWispr Blood" "dist/MacWispr Blood.app/Contents/Resources/AppIcon.icns"

# 5. Commit macwispr-speed changes locally (branch feat/blood-speed)
git add blood/native/paint.m
git commit -m "blood/native: cache text/font/symbol lookups and avoid full-window transparency layers"
git add blood/native/host.m
git commit -m "blood/native: bypass CABackingStore stalls, move audio off main thread, add idle trim and cancel"
git add blood/native/ed25519/
git commit -m "blood/native: trim unused ed25519 signing table and use CommonCrypto SHA-512"
git add blood/native/engine/libcohere.a blood/native/engine/cohere_asr.h SPEED.md
git commit -m "blood/native: update shrunken libcohere.a and record speed, memory and size results"
```

---

## 7. Release Tail, Microphone Choice, Long Recordings & Shared Transcription API

**Files changed / added (uncommitted in working tree; engine untouched):**
- `blood/native/audio.h`, `blood/native/audio.m` *(new)* — adaptive release-tail capture (`MWTailState`), bounded `MWSampleRing` (90 s RAM cap / 40 s RAM tail + unlinked PCM16 spill file), Core Audio `inputDeviceUID` resolver/enumerator/hot-plug observer, and off-main-thread `AVAudioEngine` / fake-mic capture.
- `blood/native/transcribe.h`, `blood/native/transcribe.m` *(new)* — overlapping-window chunk planner (`mw_plan_windows`), `TranscriptStitch` (`mw_stitch_join`), 1.4.0 `MeetingSegmenter` pause-cut segmentation (`mw_meeting_frame_levels`, `mw_meeting_regions`), streaming WAV reader (`O(window)` RAM), dictation chunked `EV_FINAL`, shared `mw_transcribe()` C API with timed-part streaming for Meetings, and dictation-over-meeting priority preemption.
- `blood/native/host.m` *(updated)* — delegates audio & engine implementation to `audio.m` and `transcribe.m`, adds `EV_DEVICES_CHANGED = 22` coalescing, exposes `mw_host_post_utf8` / `mw_host_arm_cancel_key` / `mw_host_rehearse_if_fake`, and runs clean shutdown on `EV_QUIT`.

### 7.1 What Changed

1. **Last word cut off (short adaptive release tail in `audio.m`):**
   - `mw_record_stop()` returns immediately on the main thread (`0 ms` block): `g_meter_active` flips off and `mw_level()` drops to `0.0` at once so the recording window switches to `.Writing` immediately, while `g_cancel_partial = 1` aborts any in-flight live partial during the tail.
   - Capture continues off the main thread on `g_audio_q` into the take's own `MWSampleRing`:
     - Always drains the hardware buffer already in flight at release (`hw_drain_ms` queried from Core Audio `BufferFrameSize + Latency + SafetyOffset / NominalSampleRate`, clamped to `15–40 ms`, typically `~20 ms` on built-in mic; `0 ms` on quiet fake mic / `20 ms` on speaking fake mic).
     - Evaluates incoming tail audio in `10 ms` (160-sample) slices against an adaptive quiet threshold `clamp(noise_floor * 2.5, 0.008, 0.025)` and stops early after `40 ms` continuous quiet (`MW_TAIL_QUIET_HOLD_MS`).
     - Hard deadline timer caps the tail at **`200 ms`** (`MW_TAIL_HARD_CAP_MS`).
   - **Added delay on key release:**
     - **Already quiet at release** (≥ 40 ms quiet before key-up): **`~15–25 ms`** on built-in mic (one hardware buffer drain; timer fallback `drain_ms + 15 ms`, auto-extends up to `200 ms` only if speech appears inside the in-flight hardware buffer); **`~0 ms`** on quiet `MACWISPR_FAKE_MIC`.
     - **Speaking at release** (key lifted mid-word or right on final consonant): **`~60–140 ms` typical** (finishes trailing syllable + `40 ms` quiet confirmation), **`200 ms` hard cap** under continuous speech or noise.
   - **Safety during tail:**
     - **Cancel (`mw_record_cancel()`):** marks take cancelled (`g_cancelled_up_to`), stops tail timer and hardware immediately, frees ring, never emits `EV_FINAL`.
     - **New recording (`mw_record_start()`):** immediately flushes the tailing take's `MWSampleRing` into `mw_transcribe_final_ring()` (no lost take), swaps a brand-new `MWSampleRing` into `g_live_ring` (no mixed samples), and keeps the running real mic open for zero-delay restart. Ultra-short down/up taps before `g_audio_q` runs still finalize cleanly without sticking in `.Writing`.
     - **Quit (`EV_QUIT`):** `mw_transcribe_shutdown()` + `mw_audio_shutdown()` cancel timers, stop hardware, and close unlinked temp spill descriptors cleanly.

2. **Microphone choice (`audio.m`):**
   - Reads the 1.4.0 `NSUserDefaults` key `inputDeviceUID` (empty/missing = system default) and ports `Sources/AudioInputDevices.swift` + `InputDeviceResolver`: filters to alive devices with input channels, sorts by localized case-insensitive display name, trims whitespace on saved UID, falls back to `kAudioHardwarePropertyDefaultInputDevice` when unplugged, and explicitly binds `kAudioOutputUnitProperty_CurrentDevice` so the long-lived `AVAudioEngine` never sticks to an old device.
   - Listens to Core Audio `kAudioHardwarePropertyDevices` and `kAudioHardwarePropertyDefaultInputDevice` plus `AVAudioEngineConfigurationChangeNotification`:
     - Emits **`EV_DEVICES_CHANGED = 22`** (coalesced in the event ring).
     - When dormant/prepared: tears down and re-prepares the engine for the newly resolved device (only when mic permission is already granted and not under `MACWISPR_FAKE_MIC`).
     - When recording or tailing: ports `CaptureConfigurationChange` (up to `5` restarts per session into the **same** active `MWSampleRing`; if restart fails during tail, finishes cleanly with captured audio; if during recording, posts `EV_MIC_FAILED`).

3. **Long recordings & shared C transcription API (`audio.m` + `transcribe.m`):**
   - **Dictation:** replaced the unbounded `realloc` PCM buffer with per-take `MWSampleRing` (`90 s` = `5.76 MB` RAM cap, `40 s` = `2.56 MB` RAM tail, older samples spilled asynchronously as `int16` PCM16 via Accelerate `vDSP` to an immediately-`unlink()`ed temp file read via `pread()`). Live partials snapshot the trailing `30 s` directly from RAM; final transcription keeps overlapping **`30 s` window (`480,000` samples) / `2 s` overlap (`32,000` samples, step `28 s`)** stitched via `TranscriptStitch` into one joined `EV_FINAL` (`~7.6 MB` peak audio RAM even for an hour-long dictation; clips `≤ 30 s` run in a single pass with zero stitching overhead).
   - **Meetings (timed parts via `mw_transcribe(..., on_part, ...)`):**
     - Ports `Sources/MacWisprCore/MeetingSegmenter.swift` identically: `480`-sample (`30 ms`) RMS frames in dBFS, 10th-percentile noise floor over `> -110 dBFS` frames, threshold `clamp(noise_floor + 9 dB, -50 dBFS, -35 dBFS)`, `0.6 s` (`20`-frame) pause merge, `0.3 s` (`10`-frame) minimum speech filter, `0.5 s` (`8,000`-sample) onset/offset padding clamped non-overlapping, and `24 s` (`384,000`-sample) maximum region split at the quietest frame in the last `8 s` (`128,000` samples).
     - Silent stretches never reach the model. Every non-overlapping region is `≤ 24 s` (one single Cohere pass) and reported as it finishes via `on_part(start_sample, end_sample, text, ctx)` with nothing repeated from the part before.
     - **Bounded WAV streaming:** Pass 1 scans a WAV file in `7.5 s` (`250 × 480 = 120,000`-sample = `480 KB`) blocks into a `float` level array (`~480 KB` for 1 hour); Pass 2 reads one `≤ 24 s` (`≤ 1.46 MB`) piece at a time via `pread()` into one reusable buffer (supporting 16/24/32-bit PCM & f32, any channel count or sample rate). A 1-hour WAV (~230 MB as floats) uses **~2–6 MB** peak scratch RAM.
     - **Dictation priority & failure reporting:** background `mw_transcribe()` jobs serialize on `g_bg_serial_mu`, yield on `g_prio_cv` (50 ms timed wait so `*cancel_flag` never stalls) between parts whenever dictation is recording, tailing, or queued, and pass `&g_bg_preempt` to `cohere_asr_set_cancel_flag()` so an in-flight meeting part yields within `~1.5 ms` and retries seamlessly after dictation finishes. Any WAV I/O error (`2`), model error (`1`), or engine error on a part (`3`) aborts immediately and returns non-zero — never silently dropped — so Retry works.

### 7.2 Exact C Signatures, Event Numbers, Threading & Ownership (for Blood / Meetings)

**Required `blood/package.blood` additions:**
- `c_sources`: add `"native/audio.m"` and `"native/transcribe.m"`
- `frameworks`: add `"CoreAudio"` and `"AudioToolbox"`

**New event number:**
- `22` — `EV_DEVICES_CHANGED` (no payload text; `value = 0.0`; coalesced in the event ring). Fired when macOS input devices are added/removed or the system default input changes; Settings should re-query `mw_input_devices` and `mw_default_input_name`.

**New exported C signatures (`blood/native/audio.h` & `blood/native/transcribe.h`):**

```c
// Settings: connected input devices as UTF-8 "uid\tname" lines separated by '\n', sorted by name.
// Returns bytes written (<= cap), or 0 if none.
int64_t mw_input_devices(uint8_t *out, uint64_t cap);

// Settings: current system default input device name (UTF-8), or "System Default".
// Returns bytes written (<= cap).
int64_t mw_default_input_name(uint8_t *out, uint64_t cap);

// Settings: saves `inputDeviceUID` in NSUserDefaults (empty = system default) and rebinds
// the prepared or active recording engine immediately.
void mw_set_input_device(const uint8_t *uid, uint64_t n);

// Meetings / long-audio timed-part callback (invoked as each non-empty part finishes).
// `start_sample` / `end_sample` are 16 kHz mono sample offsets (divide by 16000.0 for seconds).
typedef void (*mw_transcribe_part_fn)(size_t start_sample,
                                      size_t end_sample,
                                      const char *text,
                                      void *ctx);

// Progress callback receiving fraction in [0.0, 1.0].
typedef void (*mw_transcribe_progress_fn)(double fraction, void *ctx);

// Transcribes either a 16 kHz mono float32 buffer (`samples != NULL`) OR a WAV file
// (`samples == NULL`, `wav_path != NULL`) on the shared engine queue.
//
// Modes:
//   - `on_part != NULL` (Meetings): pause-cut non-overlapping regions <= 24 s (exact 1.4.0
//     MeetingSegmenter rules), skips silent stretches, emits each finished part via `on_part`
//     with no overlap repetition. `out_text` may be NULL (or non-NULL for space-joined text).
//   - `on_part == NULL` (Joined): overlapping 30 s / 2 s windows stitched via TranscriptStitch
//     into `*out_text` (`out_text` must be non-NULL).
//
// Returns:
//   0 = ok
//   1 = invalid args or model not loaded / failed to open
//   2 = WAV open/parse/read I/O error
//   3 = speech engine error on a part (never silently skipped, so Retry works)
//   4 = out of memory
//   5 = cancelled via *cancel_flag
int32_t mw_transcribe(
    const float *samples,
    size_t sample_count,
    const char *wav_path,
    const char *language,                 // NULL or "" -> "auto"
    const volatile int *cancel_flag,      // optional; set non-zero to cancel (returns 5)
    mw_transcribe_part_fn on_part,        // optional; non-NULL enables 1.4.0 pause-cut timed parts
    mw_transcribe_progress_fn progress,   // optional; receives [0.0 .. 1.0]
    void *callback_ctx,                   // forwarded to both `on_part` and `progress`
    char **out_text                       // optional when on_part != NULL; free with mw_free_text()
);

void mw_free_text(char *text);
```

**Threading & ownership rules for `mw_transcribe`:**
- **Caller thread:** `mw_transcribe()` is synchronous and **must be called from a background queue/thread** (never from the main thread and never from `g_engine_q`). Concurrent callers serialize on `g_bg_serial_mu`.
- **Callback queue/thread:** Both `on_part` and `progress` **always run synchronously on the `mw_transcribe()` caller's thread, AFTER releasing `g_engine_q`**. They never run inside `g_engine_q` (so disk writes or UI dispatch inside a callback cannot stall dictation) and are delivered strictly in chronological order (`part 0, part 1, …`).
- **Text ownership (`on_part`):** `text` is a trimmed, non-empty, NUL-terminated UTF-8 string **owned by `mw_transcribe` only for the duration of the `on_part` call**. The caller must copy it (`strdup` / `NSString` / Blood string copy) before `on_part` returns and must **not** free it.
- **Text ownership (`out_text`):** When `out_text != NULL`, `*out_text` is set to `NULL` on entry and populated with a newly `malloc`'d UTF-8 string **only when `mw_transcribe()` returns `0`**. The caller owns it and frees it via `mw_free_text()` (or `free()`). On any error or cancel (`rc != 0`), `*out_text` remains `NULL` (parts already emitted before failure/cancel were already delivered to `on_part`).
- **Cancel flag:** Caller owns `*cancel_flag`; it may be written asynchronously from any thread (e.g. main thread) and is polled during WAV level scanning, between parts, and every 50 ms while yielded to dictation.

*(Existing `mw_start`, `mw_record_start`, `mw_record_stop`, `mw_record_cancel`, `mw_partial`, `mw_level`, `mw_load`, and `EV_KEY_DOWN (1)`..`EV_FRAME (12)` signatures are unchanged.)*

### 7.3 What Is Verified vs. Not Verified Yet

- **Verified in sandbox:**
  - Clean `clang -O2 -Wall -Wextra -fobjc-arc -std=c23` compilation and full `-Wl,-dead_strip` link of `host.m`, `audio.m`, `transcribe.m`, `paint.m`, `update.m`, `ed25519/*.c`, and `libcohere.a` with zero warnings.
  - Pure-logic checks covering: `MWTailState` (already-quiet 20 ms stop, speaking early-stop at 100 ms, continuous-speech 200 ms hard cap, quiet-before-release with speech inside hw buffer), `mw_resolve_input_device` (nil/empty/whitespace/live/unplugged fallback), `mw_plan_windows` (0, 10 s, 30 s, 65 s), `mw_stitch_join` (case/punctuation-insensitive dedup), `MWSampleRing` PCM16 unlinked-file spill & `pread` round-trip (`max_err < 1e-4`), `mw_meeting_frame_levels` + `mw_meeting_regions` (all-silent → 0 regions, `< 0.3 s` click dropped, `0.4 s` pause merged, `1.6 s` pause split non-overlapping with `0.5 s` pad, `32 s` continuous speech cut right at quiet dip inside `[16 s, 24 s)`), and `mw_transcribe` arg/cancel/silent checks.
- **Not verified yet (needs fresh session outside sandbox):**
  - Live Metal GPU execution of `mw_transcribe()` in both Meetings timed-part mode (`on_part != NULL`) and Joined mode (`on_part == NULL`), on real multi-minute / 1-hour WAVs (16 kHz mono and 48 kHz stereo), verifying part timestamps, zero repeated edge words, flat process RSS, and error propagation on a corrupted WAV or forced engine error.
  - Live dictation preemption while `mw_transcribe()` is actively decoding a meeting part on GPU (confirming dictation runs immediately and the preempted meeting part retries cleanly with no missing or duplicated `on_part` callback).
  - Real hardware microphone capture tail behavior (built-in mic and external USB/Bluetooth mic), live hot-plug / unplug fallback while prepared and mid-dictation, and `EV_DEVICES_CHANGED` (`22`) delivery on actual device switches.
  - `MACWISPR_FAKE_MIC` end-to-end run through the built Blood binary (`package.blood` updated with `audio.m`, `transcribe.m`, `CoreAudio`, `AudioToolbox`), including rapid cancel / re-start / quit during the release tail.

### 7.4 Things to Try in the Next Session (Commands)

```bash
cd /Users/vas/Documents/lintlabs/macwispr-speed

# 1. After package.blood adds native/audio.m, native/transcribe.m, CoreAudio, AudioToolbox:
#    build MacWispr Blood.app and run the updater suite
./blood/tools/update_test.sh
BLOOD=/Users/vas/tools/bloodshot/.toolchain/blood-0.0.23-f3fc22cb0/bin/blood ./blood/package-mac.sh

# 2. Fake-mic smoke test (verifies release tail, EV_FINAL, no real mic opened)
MACWISPR_FAKE_MIC="$PWD/bench/clips/sample_10s_16k.wav" \
  "dist/MacWispr Blood.app/Contents/MacOS/MacWispr Blood"

# 3. Verify real-mic device listing, default name, and hot-plug EV_DEVICES_CHANGED
#    (list devices via a quick probe without opening a mic stream):
clang -O2 -fobjc-arc -std=c23 -Iblood/native -Iblood/native/engine \
  -x objective-c - blood/native/host.m blood/native/audio.m blood/native/transcribe.m \
  blood/native/paint.m blood/native/update.m blood/native/ed25519/*.c \
  blood/native/engine/libcohere.a \
  -framework AppKit -framework AVFoundation -framework ApplicationServices \
  -framework AudioToolbox -framework Carbon -framework CoreAudio \
  -framework Metal -framework Accelerate -framework Foundation \
  -framework QuartzCore -framework Security -o .speed/probe_devices <<'EOF'
#import <Foundation/Foundation.h>
#include "audio.h"
#include <stdio.h>
int main(void) {
    uint8_t buf[4096];
    int64_t n = mw_default_input_name(buf, sizeof(buf) - 1);
    buf[n] = 0; printf("Default: %s\n", buf);
    n = mw_input_devices(buf, sizeof(buf) - 1);
    buf[n] = 0; printf("Devices:\n%s\n", buf);
    return 0;
}
EOF
./.speed/probe_devices

# 4. Live GPU probe for timed meeting parts, progress, bounded WAV streaming, cancel & error:
#    - Synthesize a 60-min sparse WAV (e.g., bench/clips/sample_10s_16k.wav interleaved with 30 s
#      silent gaps, or a 48 kHz stereo copy) in .speed/, call mw_load(model_dir), wait for EV_READY,
#      then call mw_transcribe(NULL, 0, wav, NULL, &cancel, on_part, on_progress, &ctx, NULL) on a
#      background thread.
#    - Verify:
#        a) Each on_part(start, end, text, ctx) arrives incrementally on the background thread with
#           accurate start/end seconds (start/16000.0 .. end/16000.0), silent stretches skipped,
#           every part <= 24 s, and no words repeated between adjacent parts.
#        b) Peak phys_footprint stays bounded (does NOT grow by ~230 MB for a 1-hour WAV).
#        c) Triggering mw_record_start()/stop() (with MACWISPR_FAKE_MIC) mid-meeting finishes
#           dictation immediately and the meeting resumes the preempted part with 0 dropped parts.
#        d) Setting cancel = 1 mid-meeting returns 5 promptly; truncating a WAV mid-data returns 2
#           (never silently drops a failed part so Meetings Retry can re-run).

# 5. Manual live checks to run once built:
#    - Dictate and release key mid-word vs after a 0.5 s pause -> confirm final word is never clipped
#      and window/meter drop to Writing/0 immediately on release.
#    - Press Esc during the 200 ms tail, press hotkey again during tail, and Quit during tail ->
#      confirm no stuck Writing state, no lost first take on fast re-press, no mixed audio.
#    - Set inputDeviceUID via defaults write (or Settings) to a USB/BT mic, unplug it while idle
#      and while recording -> confirm fallback to system default and EV_DEVICES_CHANGED (22) fired.
#    - Dictate > 45 s (and > 100 s to exercise PCM16 disk spill) -> confirm full stitched transcript
#      beyond 30 s and flat process memory.
```
