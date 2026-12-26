# MacWispr 1.4.0 — Cohere Nano, readable errors, Redux install fix

**Status:** release candidate, not published.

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
  nanoattention's Metal kernels, no Python. Needs macOS 15. Default for new installs;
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

## Engine
`Vendor/CohereASR.xcframework` is built by `scripts/build-cohere-engine.sh` from
nanoattention v0.3.91 (MIT). The app only uses the C header `cohere_asr.h`, so another
engine with the same interface can replace it.
