# MacWispr in Blood compared with 1.4.0

What a user of 1.4.0 has, and where the Blood app stands. **Same**: ported and checked. **Open**: not ported yet.
**Dropped**: will not come, with the reason. The preview cannot replace 1.4.0 until nothing below is open.

## Try it

Needs macOS 15, an Apple silicon Mac, Blood 0.0.23, and the Cohere Nano model that 1.4.0 downloads (the preview does not download it yet).

    cd blood && BLOOD=/path/to/blood ./package-mac.sh && open "../dist/MacWispr Blood.app"

Hold Shift-Option-Space, speak, let go. The preview has its own settings and history and can run next to 1.4.0.
Island instead of Classic: `defaults write com.vasanthsreeram.macwispr.blood recordingWindowStyle island`

## Recording window

| 1.4.0 | State | Notes |
|---|---|---|
| Classic, light and dark | Same | Mean difference 0.38 and 0.09 of 255; 0.14 % and 0.15 % of pixels visibly different |
| Island at the notch | Same | Mean difference 0.15 of 255; 0.25 % of pixels visibly different |
| Words fade and rise one after another, Chinese and Japanese sign by sign | Same | Measured with English text only |
| Waveform, timer, check mark, "Done" with words and time | Same | The moving bars are not in the comparison: the recordings are silent |
| Mini | Open | Drawn, not compared |
| Particles: words form, then fly to the cursor (on by default) | Open | Words fade in instead |
| Words blur slightly while they fade in | Open | |
| Clear and tinted glass on macOS 26 | Open | Uses the standard material |
| Problem banner with a button to fix it | Open | The window shows a short reason instead |

How it is measured: the original Swift views run on a fixed script and save every frame with its time. The Blood app draws
the same moments, and `tools/compare.m` compares the pixels. "Visibly different" means more than 12 of 255.

* SwiftUI starts its animations up to 48 ms after the event, and not by the same amount each time. Each frame is compared with
  seven drawings, 8 ms apart, and the closest counts. A steady delay below 48 ms would therefore not show up.
* Masked in Classic: the shadow outside the card, which macOS draws. The see-through material is a flat colour in both.

## Dictation

| 1.4.0 | State | Notes |
|---|---|---|
| Hold or toggle, own shortcuts, cancel with Esc | Same | Reads the saved settings. Esc is not passed on to the app in front |
| Live words while speaking | Same | |
| Paste, type, or only copy; clipboard comes back; password fields; Dvorak | Same | Rules have unit tests; not yet tried in many apps |
| Start, stop, done and error sounds, volume | Same | The microphone opens at the first sound instead of 0.12 s later, so the start sound can be in the recording |
| Capital first letter, joined spaces | Same | |
| Speech engine | Same | 102 of 102 test clips give the same text as the engine of the first preview |
| Microphone choice | Open | Uses the system's |
| Long recordings in overlapping parts | Open | One pass; live words use the last 30 s |
| Words fly on "Paste again" and "Copy" in the menu | Open | |

## Data and settings

| 1.4.0 | State | Notes |
|---|---|---|
| `history.json` | Same | New entries go in front; every older entry keeps its exact bytes. Tested with a 24-entry file from 1.4.0. A damaged file is moved aside, never overwritten |
| Settings under `com.vasanthsreeram.macwispr` | Same for those used so far | Names and values are unchanged |
| Model folder | Same | Found and used, never changed |
| Updates | Same feed and key | Own updater, see below. Not yet tried from click to relaunch |
| Meetings folder, leaderboard identity, usage data choice | Open | Left untouched |

## Windows and the rest

All open: Home with week and streak, History with search, Meetings (microphone and other apps, notes, retry), Appearance, Configuration,
Sound, About, first-run setup with the model download, the menu bar panel, Shortcuts actions, opt-in usage data (never words or audio),
saving audio for debugging, and the `macwispr` command with its MCP server.

Not reachable in 1.4.0, so not planned: the leaderboard page, the Models and Vocabulary pages, and the language menu. 1.4.0 also sets
cloud speech and text polish to Off at every start.

## Proposals to confirm before launch

1. **Parakeet Redux (Python, uv, 797 MB on disk) is dropped.** On first launch say: "MacWispr now uses Cohere Nano, which is more accurate and faster."
   Ask before the 473 MB download. Use a Nano folder that is already there. Keep the old Redux files until the user presses "Delete old model (797 MB)".
2. **Languages.** Nano knows English, French, German, Italian, Spanish, Portuguese, Greek, Dutch, Polish, Chinese, Japanese, Korean, Vietnamese and Arabic.
   Redux also had 16 more: Bulgarian, Croatian, Czech, Danish, Estonian, Finnish, Hungarian, Latvian, Lithuanian, Maltese, Romanian, Russian,
   Slovak, Slovenian, Swedish and Ukrainian. Proposal: list the 14 in the first-launch message and keep 1.4.0 available to download.
3. **macOS 14.** Nano needs macOS 15. Proposal: mark the update as macOS 15 or later, so that Macs on 14 stay on 1.4.0 and are never offered it.
4. **Local text polish (MLX) is dropped.** Nobody loses it: 1.4.0 already turns it off at every start. An old downloaded polish model stays on disk.
5. **Cloud speech and polish.** Also off for everyone in 1.4.0. Proposal: leave them out of the first Blood release, and add them later if wanted.

## Size

The app without the speech model. Target: less than 3.5 MB installed, everything included.

| Part | 1.4.0 | Now | Budget |
|---|---:|---:|---:|
| Program, with speech engine and its shaders | 157.5 MB | 0.88 MB | 1.9 MB |
| Updater | 3.1 MB | about 0.04 MB, in the program | in the program |
| `macwispr` command | 0.86 MB | none yet | 0.6 MB, or a second name for the program |
| uv for Python | 27.9 MB | none | none |
| Icon | 0.52 MB | 0.39 MB | 0.4 MB |
| Licences, signature, rest | 0.2 MB | 0.03 MB | 0.1 MB |
| **Installed** | **about 190 MB** | **1.3 MB** | **3.0 MB** |
| **Download (zip)** | **59.4 MB** | **0.73 MB** | **1.6 MB** |

The numbers will grow as the open parts are added.

## Updater

`native/update.m` reads the same `appcast.xml` as Sparkle and checks the same EdDSA signature with the same C code. Before anything is unpacked, the
length and signature must match. Then the app inside must be MacWispr, have the version the feed promised, be newer than this one, and be signed by the
same Apple developer team. `tools/update_test.sh` tries changed bits, cut-off files, wrong, empty and missing keys, older versions, an older version under a new number, other apps
and broken signatures, and checks that the released 1.4.0 passes.
