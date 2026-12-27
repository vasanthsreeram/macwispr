# MacWispr in Blood compared with 1.4.0

What a user of 1.4.0 has, and where the Blood app stands. **Same**: ported and checked. **Open**: not ported yet.
**Changed on request**: Vas asked for something else.
**Dropped**: will not come, with the reason. The preview cannot replace 1.4.0 until nothing below is open.

## Try it

Needs macOS 15, an Apple silicon Mac, Blood 0.0.23, and the Cohere Nano model that 1.4.0 downloads (or the preview downloads it, after asking).

    cd blood && BLOOD=/path/to/blood ./package-mac.sh && open "../dist/MacWispr Blood.app"

Hold Shift-Option-Space, speak, let go. The preview has its own settings and history and can run next to 1.4.0.

## State of 1.5.0 (27 Dec 2026)

What was tried on the joined version, and what was not. The tables further down were written before; where they differ, this one counts.

| | Result |
|---|---|
| Unit tests: Blood 40, updater attacks 20, 1.4's Swift core 145 | All pass |
| Speech engine, 100 clips told that they are English, one pass and with live words | Same text as the earlier library on all 100, 1.33 % word errors. Also on an M3 Ultra with macOS 15.6 |
| Dictation with a sound file: Island, Classic, Mini, None; 45 s and 111 s; cancel; pressed again at once; animation on, Off, Reduce Motion | Works. Longer than 30 s: see 1.5.1 below |
| `history.json`: 36 edits and deletions in three spellings of the file | Every other entry keeps its exact bytes |
| Model download from a local server: whole, stopped and continued, cut off, one wrong byte, server that starts over | Works. A file with a wrong byte is never used |
| Meetings with sound files: record, transcribe, echo, retry, quit and crash while recording; one hour: 13 s, 142 MB, also with dictations in between | Works |
| 1.4's `macwispr` command and MCP server on these files | Works; it is in the app at the same path |
| Update from 1.4.0 by Sparkle, click to relaunch, macOS 15.6, with a build numbered 2.0.0 | Works. History, meetings, settings and shortcut stay. 1.4.0 had to be given a missing Swift library first, without which it does not start on macOS 15 |
| Update from 1.3.0, own updater from click to relaunch, macOS 14 | Not tried |
| Real microphone, real sound of other apps, pasting into other apps, clicking through by hand | Not tried here |
| Texts of 1.5.0 itself, after the switch to English | Only looked at in one picture |

Not shown because they would do nothing: usage data, the leaderboard, saving audio for debugging (`UNFINISHED` in `app.blood`).
Whoever is on the public leaderboard stays there; this version cannot take the row away.

## Fixed in 1.5.1 (27 Dec 2026)

* **Words written twice after 30 s.** Parts overlapped by 2 s and were joined only when the overlap was the same word for word, so one word cut in
  two kept all of it twice. A part now ends in a pause of its last 8 s, without overlap. Without a pause it overlaps, and up to two wrong words at the
  seam no longer keep the rest from matching. 16 recordings of 80 to 110 s (LibriSpeech, half of them with the pauses taken out), 12 starting points
  each: doubled words in 64 of 189 texts before, in none of 191 now. Word errors 2.49 % to 2.53 % with pauses, 3.96 % to 2.58 % without.
* **Text lost when quitting right after a dictation.** Quitting stopped the engine at once. The app now writes and hands over the text first (at most
  60 s), also when it is quit while recording or to put an update in place.

## Recording window

Difference per pixel, 0 to 255, averaged over the frames. "Visible" is the share of pixels that differ by more than 12.

| 1.4.0 | State | Frames | Mean | Visible |
|---|---|---:|---:|---:|
| Classic, light | Same | 305 | 0.45 | 0.26 % |
| Classic, dark | Same | 305 | 0.22 | 0.27 % |
| Classic, tinted glass, dark | Same | 305 | 0.98 | 0.29 % |
| Island | Same | 269 | 0.16 | 0.24 % |
| Mini | Same | 305 | 0.14 | 0.07 % |
| Particles forming words and flying to the cursor | Changed on request | | | |
| Moving waveform | Same | in all of the above | | |
| Problem banner, all seven messages, light and dark | Same layout | 2 pictures | | see below |

macOS 26 glass: 1.4.0 never uses it. "Tinted" is the ordinary material with 18 % of the accent colour, and so it is here.

How it is measured: `tools/reference` runs 1.4's own controller, views and particle code through one dictation and saves every frame with its time and
every microphone level. The Blood app draws the same moments with the same levels, and `tools/compare.sh` compares the pixels.

* Each window frame is compared with seven drawings, 8 ms apart, and the closest counts, because SwiftUI starts its animations up to 48 ms after the
  event. The steady delay is therefore measured on its own, below.
* Masked outside Island: the shadow around the card, which macOS draws. The see-through material is a flat colour in both.
* Not the same on purpose: while Classic grows by a line, 1.4 cuts off the corners of its card for about ten frames (up to 4.4 % of the pixels). This does not.
* The first frames of the first Island opening can differ by about 2 %: 1.4 starts it later.
* The banner's pictures from 1.4 show greyed text and a grey background, because its picture tool draws inactive windows. Position, size and wrapping are the same
  by eye; there is no meaningful number.
* Only English text was compared. Chinese and Japanese use the same rules but have no recording.

### Words settling at the cursor (changed on request)

1.4's blue particles were too much. The first port matched them (mean difference 0.0001, commit 3a60dd7); this replaces them.

| | 1.4.0 | Now ("calm") |
|---|---|---|
| New words in the window | Swirl together from blue dots | Fade in with a slight blur and a drift of 3 pt; no dots |
| Dots to the cursor | Up to 7,000, growing to almost 4x, with a shine | At most 700, all the same size |
| Colour | Shades of the accent colour | The text's colour with a fifth of the accent colour |
| Strongest | Opaque until 86 % of the way | 40 %, soft in and out, gone after 75 % |
| Path | Drops first, then five strands up to 110 pt apart | One shallow curve, 10 pt apart at most |
| Time | 0.78 s | 0.35 s |

Two more to choose from, for now with `defaults write com.vasanthsreeram.macwispr.blood cursorAnimation quiet` or `glide`: half as many dots and fainter, or no dots, where the
text itself blurs and sinks a little towards the cursor. The text is
inserted before the animation starts. `snapshot film` and `tools/film.sh` make films of it.

Graphics time per frame at 760 x 460 pt, 2x: 1.4 0.23 ms on average, calm 0.14, quiet 0.22, glide 0.28. All are far below the 16.7 ms of a frame, so the
particles were not what made the app feel slow. The flight now takes 21 frames instead of 46.

Off (changed on request): 1.4's value `particleTextEnabled` decides, so whoever turned it off stays off. `cursorAnimation` only picks the style when it is on.
Off means no dots, no blur or glide to the cursor and no fade on arriving words, in every style; 1.4 still faded words in. macOS Reduce Motion does the same.
The value is read at the start of every dictation, so no restart is needed. The level bars and the opening and closing of the window stay, and with the closing
Island its words still fade out. The switch is "Text animation" in Appearance.

### Delay

From the event to the first change that the window server shows, with `tools/latency.sh`. Medians on an M5 MacBook with a 60 Hz screen, particles off.

| | 1.4.0 | Blood |
|---|---:|---:|
| Island, start | 36.7 ms | 18.7 ms |
| Island, new words | 34.2 ms | 8.3 ms |
| Classic, start | 43.5 ms | 17.9 ms |
| Classic, new words | 23.8 ms | 11.5 ms |

3 runs each, 5 to 12 events for new words, polled every 1 to 3 ms. For 1.4.0 the time counts from its window controller, so the way from the
key to there is not included. For Blood it counts from the queued key event. The microphone and the speech engine are not part of this.

## Dictation

| 1.4.0 | State | Notes |
|---|---|---|
| Hold or toggle, own shortcuts, cancel with Esc | Same | Reads the saved settings. Esc is not passed on to the app in front |
| Live words while speaking | Same | |
| Paste, type, or only copy; clipboard comes back; password fields; Dvorak | Same | Rules have unit tests; not yet tried in many apps |
| Start, stop, done and error sounds, volume | Same | The microphone opens at the first sound instead of 0.12 s later, so the start sound can be in the recording |
| Capital first letter, joined spaces | Same | |
| Speech engine | Same | 102 of 102 test clips give the same text as the engine of the first preview |
| Microphone choice | Written, not tried | The recorder uses it, also when it changes while recording |
| Long recordings in overlapping parts | Same | 30 s parts that overlap by 2 s; live words use the last 30 s |
| Finding the text cursor, also in browsers and Electron apps | Same | Ported line by line; tried with a made-up position only |
| "Paste again" and "Copy" in the menu | Written, not tried | Gives the keyboard back to the app in front first; 1.4 pasted at once |

## Data and settings

| 1.4.0 | State | Notes |
|---|---|---|
| `history.json` | Same | New entries go in front; every older entry keeps its exact bytes. Tested with a 24-entry file from 1.4.0. A damaged file is moved aside, never overwritten |
| Settings under `com.vasanthsreeram.macwispr` | Same for those used so far | Names and values are unchanged |
| Model folder | Same | Found and used. The released app downloads into it and "Re-download" replaces it; a preview has its own and never changes the released app's |
| Updates | Same feed and key | Own updater, see below. Not yet tried from click to relaunch |
| Usage data and leaderboard choice | Same | Nothing is sent yet, see above |
| Meetings folder | Same | |
| Leaderboard identity | Open | Left untouched |

## Windows and the rest

"Written" means that it compiles and one picture was compared with 1.4's by eye. Nothing here was clicked through yet.

| 1.4.0 | State | Notes |
|---|---|---|
| Main window, sidebar, toolbar with the microphone menu | Written | Drawn by Blood, with real macOS controls. Size and place are remembered |
| Appearance | Written | The four window tiles move closer in a narrow window; 1.4 cuts the last one off |
| Configuration | Written | One speech model, so no choice and no "Recommended". The leaderboard line does not show the public name |
| Sound, About | Written | About names mlx-asm as the engine |
| First-run setup | Written | New: asks before the 473 MB download, can stop, goes on from there, checks SHA-256. Microphone has an Allow button |
| Usage data sheet | Written | Opens from Configuration; not shown by itself after the first start, because nothing is sent |
| Menu bar panel | Written | "Last dictation" cannot be selected with the mouse; Copy takes all of it |
| Menu bar icon's states | Written | |
| Home, History, Meetings | Written | Opened on macOS 15.6 with made-up data |
| Shortcuts actions, sending usage data, saving audio for debugging, the `macwispr` command with its MCP server | Open | |

Not reachable in 1.4.0, so not planned: the leaderboard page, the Models and Vocabulary pages, and the language menu. 1.4.0 also sets
cloud speech and text polish to Off at every start.

## Proposals to confirm before launch

1. **Parakeet Redux (Python, uv, 797 MB on disk) is dropped.** On first launch say: "MacWispr now uses Cohere Nano, which is more accurate and faster."
   Ask before the 473 MB download. Use a Nano folder that is already there. Keep the old Redux files until the user presses "Delete old model (797 MB)".
2. **Languages.** Decided by Vas: 1.5.0 writes English only. 1.4.0 stays available for other languages.
3. **macOS 14.** Nano needs macOS 15. Proposal: mark the update as macOS 15 or later, so that Macs on 14 stay on 1.4.0 and are never offered it.
4. **Local text polish (MLX) is dropped.** Nobody loses it: 1.4.0 already turns it off at every start. An old downloaded polish model stays on disk.
5. **Cloud speech and polish.** Also off for everyone in 1.4.0. Proposal: leave them out of the first Blood release, and add them later if wanted.

## Size

The app without the speech model. Target: less than 3.5 MB installed, everything included.

| Part | 1.4.0 | Now | Budget |
|---|---:|---:|---:|
| Program, with speech engine, particles and their shaders | 157.5 MB | 0.95 MB | 1.9 MB |
| Updater | 3.1 MB | about 0.04 MB, in the program | in the program |
| `macwispr` command | 0.86 MB | none yet | 0.6 MB, or a second name for the program |
| uv for Python | 27.9 MB | none | none |
| Icon | 0.52 MB | 0.39 MB | 0.4 MB |
| Licences, signature, rest | 0.2 MB | 0.03 MB | 0.1 MB |
| **Installed** | **about 190 MB** | **1.4 MB** | **3.0 MB** |
| **Download (zip)** | **59.4 MB** | **0.76 MB** | **1.6 MB** |

The numbers will grow as the open parts are added.

## Updater

`native/update.m` reads the same `appcast.xml` as Sparkle and checks the same EdDSA signature with the same C code. Before anything is unpacked, the
length and signature must match. Then the app inside must be MacWispr, have the version the feed promised, be newer than this one, and be signed by the
same Apple developer team. `tools/update_test.sh` tries changed bits, cut-off files, wrong, empty and missing keys, older versions, an older version under a new number, other apps
and broken signatures, and checks that the released 1.4.0 passes.
