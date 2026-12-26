# AGENTS.md — MacWispr

Instructions for coding agents working in this repository.

## Product

**MacWispr** is a macOS menu-bar voice dictation app (Apple Silicon, macOS 14+).

The **Windows x64 preview** lives in `windows/`: a Python tray app with a per-user
Inno Setup installer, CPU Parakeet v3 ONNX transcription and Silero speech segmentation.
Its build and verification instructions are in `windows/README.md`; CI exercises the
installed app through a signed virtual audio endpoint on a Windows VM. Keep the macOS
Swift implementation and release line separate. Windows preview tags use `windows-v*`
and are prereleases, preserving macOS Latest and the Sparkle appcast. Ship from `main`
after Windows verification. The website's `DOWNLOADS` binding serves installers from
the existing `macwispr-downloads` R2 bucket.

**Both sites run on Workers and deploy together with `cf`** (no Wrangler login needed):
`cd website-worker && ./deploy.sh`. One script and config (`cloudflare.config.ts`) serves
fuckwisprflow.com from `website/` and macwispr.lintlabs.org + macwispr.lintware.com from
`website-macwispr/`, plus `/download/*` from the `macwispr-downloads` R2 bucket. `deploy.sh` stops
if the two sites link different versions or a file that is not in R2 yet, so upload first.
The domains reach the Workers through routes; their DNS still points at the old Pages projects
`fuckwisprflow` and `macwispr`. **Keep those projects**: deleting them breaks the DNS target.
Removing the routes rolls a site back to its last Pages deployment. Do not deploy to Pages.

- **1.4.0: two on-device models** — **Cohere Nano** (in process, nanoattention Metal kernels, macOS 15+, default for new installs) and Parakeet Redux. See [RELEASE_1.4.0.md](docs/context/RELEASE_1.4.0.md). Show errors only through `UserNotice`.
- **1.3.0: one model, nothing to configure** — Moondream **Parakeet Redux** via the Photon
  runtime (Python sidecar, installed on first launch by the bundled `uv`). See
  [RELEASE_1.3.0.md](docs/context/RELEASE_1.3.0.md). Qwen / Parakeet v3 / cloud code paths
  remain in the source but are not reachable from the UI.
- **Live partials (local Qwen + Parakeet):** while the mic is open, re-run ASR on the growing buffer and show a monochrome multi-line draft HUD; **final full pass on release** — [docs/context/LIVE_PARTIALS.md](docs/context/LIVE_PARTIALS.md)
- **Meetings:** record mic + other apps' audio (Core Audio process tap), transcribe on-device after stop, save audio + transcript per meeting. **Agent access:** bundled `macwispr` CLI + MCP server (read-only history + meetings) — [MEETINGS_AND_AGENT_ACCESS.md](docs/context/MEETINGS_AND_AGENT_ACCESS.md)
- Optional: BYOK cloud STT (OpenAI / ElevenLabs) + optional **local polish** (off by default; Qwen3.5 SFT via MLX **4-bit** — **not** in Sparkle zip; downloads ~400 MB from HF on enable into Application Support — [POLISH_TRAINING.md](docs/context/POLISH_TRAINING.md))
- Global hotkey: **⌥Space** (hold or toggle)
- Inserts text system-wide (Accessibility required for paste / event tap)
- Marketing site: [fuckwisprflow.com](https://fuckwisprflow.com)
- Sparkle updates: appcast at `https://fuckwisprflow.com/appcast.xml`
- Latest **stable** ship line: **1.2.11** from **`main`** only (Developer ID Team `UTSTY3J6NS`; long-dictation memory bounds + idle unload; SuperGrok quota banner; mic picker + recordable hotkeys; polish download-on-enable, not in zip)
- Prior stable: **1.2.10** (SuperGrok STT opt-in + live partials)
- **Do not** launch repo `dist/MacWispr.app` — LaunchServices can prefer it over `/Applications`
- **Do not** include branch `feat/native-lfm-polish` (LFM2.5 fine-tuned polish) in 1.2.4 — keep that branch separate

## Repo map

| Path | Role |
|------|------|
| `Sources/` | Swift app (SwiftPM product `MacWispr`) |
| `scripts/` | build, sign, DMG, release, install |
| `website/` | Marketing (edgy) + **Sparkle appcast** (Cloudflare Worker `fuckwisprflow-site`) |
| `website-macwispr/` | Soft product site (Cloudflare Worker `macwispr-site`) |
| `docs/` | GitHub Pages product page + agent context |
| `docs/context/` | Architecture, language/stack choice, signing, known issues (agent-oriented) |
| `docs/context/POLISH_TRAINING.md` | On-device **polish** SFT log (Qwen3.5 Base, two-pass data, metrics) — R&D |
| `docs/context/POLISH_RND_PUBLIC_BRIEF.md` | Public-facing R&D copy deck for website timeline |
| `PRIVACY.md` | Public telemetry / privacy contract |
| `Info.plist` | Bundle ID, version, Sparkle feed URL / public key |
| `dist/` | Built `.app` / zip / DMG (local; do not commit) |

### Important sources

| File | Responsibility |
|------|----------------|
| `AppState.swift` | Recording, phases, hotkey callbacks, telemetry hooks, history |
| `ASRModelSize.swift` | On-device model catalog (Qwen + Parakeet) + RAM default |
| `HotkeyManager.swift` | CGEvent tap + Carbon hotkey + NSEvent backup |
| `TranscriptionEngine.swift` | Local **Qwen3ASR** (MLX) + **ParakeetASR** (Core ML) actor |
| `ParticleTextOverlay.swift` / `CaretLocator.swift` | Particle text (optional): words form in the HUD, then fly to the text cursor (Metal, runs only while moving; reads caret position, never field contents). Preview: `MacWispr --render-ui <dir> --hud-demo` |
| `ListeningHUDController.swift` | Optional banner under menu bar (Listening / Done + STT latency) |
| `FeedbackSounds.swift` | Configurable system-sound chimes + volume |
| `Telemetry.swift` | Opt-in PostHog batch client (whitelisted events only) |
| `StatusBarController.swift` / `MenuBarView.swift` | Menu bar popover (stats + nav; single hosting controller) |
| `DashboardView.swift` | Time Saved + top-right Local model chip |
| `FailureBannerController.swift` | Non-activating failure banner |
| `OnboardingView.swift` | First-run checklist |
| `SettingsView.swift` | Simplified tabs: General / Transcription / Hotkeys / About |
| `TextPolisher.swift` | On-device MLX polish (bare `### Input`/`### Output`; polish **before** paste) |
| `PolishLocalModel.swift` | Local polish pack catalog + HF download-on-enable (default Qwen enum SFT; optional LFM) |
| `DevCaptureStore.swift` | Opt-in **dev mode**: local WAV + raw/polished text under Application Support |
| `SparkleUpdater.swift` | Check for Updates |
| `MeetingController.swift` / `MeetingCapture.swift` / `MeetingsView.swift` | Meeting recording, processing, Meetings pane |
| `MacWisprCLI/` | `macwispr` CLI + MCP server (shipped as `Contents/Helpers/macwispr`) |
| `MacWisprCore/AgentData.swift` | Data folder layout + read API shared by app and CLI |

## Privacy & telemetry (must not regress)

- Telemetry is **opt-in, off by default** (`Telemetry.shared` / Settings → Privacy).
- **Never** send: transcript text, audio, vocabulary, clipboard, API keys, hardware serials, precise location, raw timings.
- Allowed events only: `hotkey_health`, `dictation_completed`, `dictation_failed`, `opt_in`, `opt_out`.
- Transport: HTTPS PostHog `/batch` (US), anonymous install UUID.
- Project write key lives in `Telemetry.swift` (client `phc_…` key — not a personal API secret).
- Public contract: `PRIVACY.md`. Update it if the collect list changes.
- Fail-silent: network errors must never block dictation.
- **Dev capture** (Settings → Developer, or `MACWISPR_DEV_CAPTURE=1`): local WAV + text stages only; never telemetry. `DevCaptureStore`.
- **Beta polish telemetry** (opt-in only): buckets / booleans on `dictation_completed` + coarse `ui_open` — **never** pre/post transcript text or keystrokes.

## UX conventions (current)

### Status surfaces

- **Primary:** system **menu bar** `NSStatusItem` (Apple’s Mac surface for live status — not Dynamic Island).
- **Optional banner:** floating non-activating capsule **under** the menu bar (Listening + timer; Done + word count + STT latency). Not a notch-integrated island (no third-party API for that on Mac).
- Failure: non-activating banner with Fix Accessibility / Open Setup.

### Sounds

- Master toggle + **volume** + **per-event chime** (start / stop / done / error) via `FeedbackSoundPreferences`.
- Soft ceiling so 100% isn’t ear-splitting next to a laptop mic.
- Optional mute detection when chimes are enabled but output is muted.

### Main window layout (left sidebar — SuperWhisper-style)

No nested top TabView. One left rail:

- **Home** — dashboard (time saved)
- **Models** — download / delete / select ASR catalog
- **Vocabulary** — custom words
- **Appearance** — recording window Classic / Mini / None + live draft toggle
- **Configuration** — insertion, WPM, privacy, polish, language, cloud keys
- **Sound** — dictation mode, chimes, hotkey help
- **History** / **Dictate** / **About**
- **Dashboard chip** — quick model switch (same catalog as Models)

### Dictation modes

| Mode | ⌥Space |
|------|--------|
| Hold | Down start / up stop+transcribe |
| Toggle | Down toggles start/stop |

### On-device engines (user labels)

| UI name | Hardware | Languages (cue) | Custom vocab |
|---------|----------|-----------------|--------------|
| Qwen 0.6B (En + Asian) | MLX / GPU | English + Asian | Yes |
| Qwen 1.7B (En + Asian) | MLX / GPU | English + Asian | Yes |
| Parakeet v3 (En + EU) | Core ML / ANE | English + European | No |

Catalog: `ASRModelSize.swift` (`displayName` / `shortName`).

## Build & local test (before release)

```bash
# Full Xcode.app required (not CLT alone) for mlx.metallib
./scripts/preflight-xcode.sh

# Local install (Developer ID if .env.signing present; skip notary with unset MACWISPR_NOTARY_PROFILE)
set -a && source .env.signing && set +a
unset MACWISPR_NOTARY_PROFILE
export MACWISPR_VERSION=1.2.4
./scripts/build-app.sh
rm -rf /Applications/MacWispr.app && cp -R dist/MacWispr.app /Applications/
open -a MacWispr
```

## Release (short)

**Always ship from `main`.**

| Line | Doc | GitHub |
|------|-----|--------|
| **Stable 1.3.0** | [RELEASE_1.3.0.md](docs/context/RELEASE_1.3.0.md) | `latest` + Sparkle appcast |
| **Prior stable 1.2.10** | [RELEASE_1.2.10.md](docs/context/RELEASE_1.2.10.md) | previous production |

### GitHub Actions (preferred)

1. Add signing secrets — [docs/CI.md](docs/CI.md)
2. Bump `Info.plist` on `main`
3. `git tag -a vX.Y.Z && git push origin vX.Y.Z` → **Release** workflow signs, notarizes, publishes, updates appcast

### Manual (local)

1. Confirm branch is `main` (not `feat/native-lfm-polish`)
2. Bump `Info.plist` / scripts version if shipping a new version number
3. `source .env.signing && export MACWISPR_VERSION=… && ./scripts/build-app.sh` (Developer ID + notary for stable; notary optional for beta)
4. For **stable** only: `sign_update` on zip → update `website/appcast.xml` → `./scripts/release.sh vX.Y.Z` → deploy appcast
5. For **beta**: `gh release create v… --prerelease` with zip+DMG (see RELEASE_1.2.4_BETA.md)

See `docs/CI.md`, `docs/SPARKLE.md`, and `docs/context/SIGNING.md`.

**Stack choice:** stay on **Swift**. Size/RAM are model + MLX-bound, not language-bound. Do not rewrite in Rust/Zig/Bun for “lighter” alone — [docs/context/LANGUAGE_STACK.md](docs/context/LANGUAGE_STACK.md).

## Do not

- Commit `.env.signing`, `.signing/`, private Sparkle keys, or `dist/`
- Force-push `main` or rewrite published release tags without explicit user request
- Draw anything over the user's text field while they dictate (tried and rejected, Dec 2026). Live words belong in the recording window: the notch **Island** style (Vas asked for it, Dec 2026), Classic or Mini
- Send transcript content through telemetry
- Full rewrite in Rust / Zig / Bun / JS unless explicitly requested (see [LANGUAGE_STACK.md](docs/context/LANGUAGE_STACK.md))
- Merge **`feat/native-lfm-polish`** into a **1.2.3** or **1.2.4-beta** cut (LFM fine-tune stays on that branch)
- Mark a **beta** GitHub release as **Latest** or put it on the Sparkle appcast without an explicit product decision
