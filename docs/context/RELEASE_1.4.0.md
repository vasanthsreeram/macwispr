# MacWispr 1.4.0 — Cohere Nano, readable errors, Redux install fix

**Status:** released 26 Dec 2026.

## Fixed
- **New Parakeet Redux installs failed** from 15 Dec 2026 with
  `'tokenizers.Tokenizer' object has no attribute 'token_to_id'`: the runtime
  installed `tokenizers` unpinned and 1.0 removed that method. Every Python package
  is now pinned exactly (`PhotonSetupPlan.packages`). Older runtimes that still work
  are kept (`isCompatible`), so updating does not re-download 700 MB.
- Problem notices with a fix button no longer vanish after 4 s (#75), appear on the
  screen in use (#72), and onboarding shows the real shortcut (#76).
- "boom", "room" and "zoom" in an error were reported as out of memory.
- Silence no longer saves an empty dictation; it says "Didn’t catch that".

## New
- **Cohere Nano** (Cohere Transcribe 2 Nano, 450M, Apache 2.0): runs in the app on
  mlx-asm, our C + Metal engine, no Python. Needs macOS 15. Default for new installs;
  people on Redux keep it and get an offer on Home.
- Weights (473 MB) are SHA-256 checked, resume after interruption, and download while
  dictation keeps working (`CohereModelStore`).
- All user-facing errors go through `UserNotice`: title, one sentence, a fix. The raw
  error is only in **Copy Details**. Do not show `localizedDescription` in the UI.

## Measured (Apple M5, 32 GB, macOS 26.6.2)
100 LibriSpeech test-clean clips, seed 7, same clips for both. Redux through the
1.3.0 app. Cohere times are from its C API on an idle machine; through the app, with a
test build running, it had the same WER with median 48 ms and p95 185 ms.

| Model | WER | Median | p95 |
|---|---:|---:|---:|
| Parakeet Redux (Photon) | 5.59% | 241 ms | 410 ms |
| Cohere Nano (nanoattention) | 1.33% | 34 ms | 83 ms |

Clean read English only. Noisy, conversational and other languages are not measured.

## Engine: mlx-asm (replaced nanoattention before release)
`Vendor/CohereASR.xcframework` is built by `scripts/build-cohere-engine.sh` from mlx-asm
`1f83538`. Same C header (`cohere_asr.h`) as nanoattention v0.3.91, which it derives from in
part (MIT). Same 100 clips, alternating runs on a shared M5; the text was identical on all 100:

| | nanoattention | mlx-asm |
|---|---:|---:|
| Memory after loading | 794 MB | 97 MB |
| Peak memory | 986 MB | 147-169 MB |
| Median, one pass | 40-46 ms | 38-39 ms |
| Median, final pass after live drafts | 44 ms | 23 ms |
| WER | 1.33% | 1.33% |

Also identical on an M3 Ultra with macOS 15.6 (Metal 3 path): 15.6 vs 15.5 ms median, peak
504 vs 420 MB. Not measured: M1, M2, M4, macOS 14.

A new clip length compiles a GPU program once per Mac (about 1 s), so the app warms up
1, 3, 6, 12 and 28 s clips after loading.

## Recording window
- **Island** style: grows out of the notch with the live words. Classic stays the default.
- **Particle animation** (Settings > Appearance): words form from particles, then fly to the
  text cursor. Off with Reduce Motion.
- Browsers and Electron apps only report their text cursor after another app asks
  (`CursorReporting`). MacWispr asks only in apps the user dictates in and undoes it on quit.
  Only positions are read, never the field's text.
- Dictation: the mic opens while the model reloads, the last words are always transcribed,
  and text is inserted before debug files are written.
