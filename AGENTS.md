# Agent instructions: build Tiny Dictate

This repository is a small native macOS menu-bar dictation app written in Swift. It links
[tinyasr](https://github.com/dkaraush/tinyasr) (a Rust static library, GPL-3.0-or-later) for on-device speech
recognition. Follow these steps to build, run, and verify it from a clean checkout.

## Local development workflow

After every app change, build and test Tiny Dictate, install the verified build in
`/Applications/TinyDictate.app`, and relaunch that copy so the user can test it immediately.
Verify that the installed executable matches the build and that the app is running from
`/Applications`. Preserve user preferences. If installation fails, report the blocker.

## Prerequisites

- macOS 15 or later on Apple silicon (arm64).
- Xcode Command Line Tools (provides `xcrun swiftc`, `codesign`, `hdiutil`, `say`, `PlistBuddy`):

  ```sh
  xcode-select --install   # skip if already installed
  ```

- Rust toolchain (`cargo`) — install with `brew install rust` or rustup.
- `ffmpeg` (only needed for the optional audio self-test).
- The tinyasr source checkout and its built static library. Clone it as a sibling directory, or set `TINYASR`
  to any path:

  ```sh
  git clone https://github.com/dkaraush/tinyasr ../tinyasr
  cd ../tinyasr && cargo build --release --features c-api && cd -
  ```

  This produces `../tinyasr/target/release/libtinyasr.a` and headers in `../tinyasr/include/`.
  Only `src/`, `include/`, `Cargo.toml` and the needed `models/*.tzf.gz` files are required.

## Build

```sh
./build.sh                 # builds build/TinyDictate.app using model en-ru-uk
MODEL=en-es-it-pt ./build.sh   # optional: pick another model pack from tinyasr/models/
```

`build.sh`:

1. Compiles `Sources/*.swift` with `xcrun swiftc` and the bridging header `Sources/bridging.h`
   (`-import-objc-header`), linking `libtinyasr.a` and the AppKit/AVFoundation/ApplicationServices/CoreGraphics
   frameworks.
2. Copies `Resources/Info.plist`, `AppIcon.icns`, `Mark.svg`, and the cue WAVs into the bundle.
3. Decompresses the model pack (`models/<MODEL>.tzf.gz` → `Resources/models/model.tzf`), `silero_vad.onnx.gz`, and
   `tinypar.tpar.gz` into the bundle.
4. Signs the app: first Apple Development identity from `security find-identity -v -p codesigning`, overridable
   with `SIGN_IDENTITY`; falls back to ad-hoc signing with a warning.

Use `xcrun swiftc` (the Xcode toolchain), not a separately installed Swift toolchain that may not match the SDK.

## Run and verify

```sh
open build/TinyDictate.app
# or install:
cp -R build/TinyDictate.app /Applications/ && open /Applications/TinyDictate.app
```

The app has no Dock icon; look for the waveform mark in the menu bar. Hold Option (⌥), speak, release — the
transcript is pasted at the cursor.

Headless verification (no permissions, no UI):

```sh
say -o /tmp/t.aiff "Hello, this is a test of tiny A S R dictation."
ffmpeg -y -i /tmp/t.aiff -ar 16000 -ac 1 -f f32le /tmp/t.f32le
build/TinyDictate.app/Contents/MacOS/TinyDictate --selftest /tmp/t.f32le --lang en --beam 8
# expected stdout: Hello, this is a test of tiny ASR dictation.

build/TinyDictate.app/Contents/MacOS/TinyDictate --jointest
# expected first line: " how are you"   (leading space added; revision 1 yields "<nil>")

# streaming session smoke test: preview changes on stderr, final text on stdout
build/TinyDictate.app/Contents/MacOS/TinyDictate --livetest /tmp/t.f32le --lang en --chunk-ms 100 --compare
# options: --chunk-ms 100  --beam 4  --pace  --compare (also prints the full-context pass)
Tests/live.sh    # end-to-end smoke test for --livetest and --selftest (needs build/TinyDictate.app)

# HUD preview without microphone or permissions (scripted waveform + sample live text)
build/TinyDictate.app/Contents/MacOS/TinyDictate --hudtest
```

Accuracy benchmark (headless, no permissions; ~25 s for 80 decodes, prints WER/CER/ser%/latency per category):

```sh
build/TinyDictate.app/Contents/MacOS/TinyDictate --bench            # synthetic say corpus
build/TinyDictate.app/Contents/MacOS/TinyDictate --bench manifest.json --verbose  # own recordings
```

Use it to A/B beam (`--beam`), context bias score (`--score`) and inference changes. Baseline at beam 16 (80 cases,
Samantha + Aman voices): clean 15.4% WER, quiet 14.7%, noise 21.2%, truncated 16.7%, overall 17.0% — dominated by
hard proper nouns (TinyDictate, SwiftUI, Xcode, Caliper Dynamics). Source: `Sources/Bench.swift`.

For local rebuilds of older installations, set `LOCAL_BUNDLE_ID` from the installed Info.plist as described in README.md. Packaging always uses the project ID and ad hoc signing.

Package a distributable DMG (runs `build.sh`, stages the app with an Applications symlink):

```sh
./package.sh              # -> dist/TinyDictate-<CFBundleShortVersionString>.dmg
```

## Architecture (where to change things)

- `Sources/main.swift` — `AppDelegate`: menu bar item/menu (including Models, Recording Indicator and Live
  Transcript submenus), state machine (idle/recording/transcribing), permission/setup flow entry, paste pipeline,
  language selection, live-session orchestration on a serial `recognitionQueue`, `--selftest`, `--jointest`,
  `--livetest` and `--hudtest` CLI modes.
- `Sources/Hotkey.swift` — `CGEventTap` on `flagsChanged`/`keyDown`/mouse-down: detects Option held alone
  (start) and released (finish), cancels when another key is pressed while Option is held, bumps the input
  revision for paste continuation (ignores synthetic ⌘V events tagged with `HotkeyMonitor.syntheticMarker`).
- `Sources/Recorder.swift` — `AVAudioEngine` input tap + `AVAudioConverter` to 16 kHz mono Float32 (mastering
  quality); selects the microphone from `Microphones`; exposes a smoothed microphone `level` for the HUD and
  forwards each converted chunk through `onChunk` (audio thread; set before `start()`, cleared by `stop()`).
- `Sources/Microphones.swift` — CoreAudio input-device enumeration, Microphone submenu selection, automatic
  fallback to the built-in mic when the system default input is Bluetooth.
- `Sources/Transcriber.swift` — tinyasr C API wrapper: `tinyasr_load_file`, `tinyasr_set_para_file`,
  `tinyasr_set_threads`, `tinyasr_file_new/push/finish/next/free`, `tinyasr_file_set_context` for context biasing
  (focused window title + up to 500 characters before the caret), beam width 16 (`TINYDICTATE_BEAM` overrides),
  plus 0.3 s leading and 0.6 s trailing silence padding.
  Recognises one language at a time. `makeLiveSession(lang:beam:lowCPU:)` opens a streaming `LiveSession` on the
  same models; the session must be pushed/finished/freed on one serial queue only.
- `Sources/SpeechModel.swift` — per-language selection between bundled TinyASR and Apple Speech (macOS 26+,
  local SpeechTranscriber); asks before installing a missing Apple speech asset and falls back to TinyASR if
  Apple Speech fails or returns empty. Live preview always uses TinyASR streaming; Apple Speech supplies the
  final pass when selected.
- `Sources/LiveSession.swift` — `tinyasr_session_*` wrapper: `push` parses the JSON events (`commit` appends final
  words, `partial` replaces open+tail pending words, `replace` at finish swaps in tinypar paragraphs, `eou` is
  ignored for now) into `LiveUpdate(committed, pending, separator, isFinal)`. The streaming pass is greedy; `beam`
  applies to the session's full-context re-decodes (4 by default).
- `Sources/Preferences.swift` — `UserDefaults`-backed `HUDSettings`: `hudStyle` (`auto`, `notchIsland`, `notchSide`,
  `capsule`, `hidden`), `liveTranscriptMode` (`off`, `hybrid`, `live`; default `hybrid`), `liveTranscriptLines`
  (1–4, default 2), `livePendingWordsDimmed` (default true).
- `Sources/HUDGeometry.swift` — `NotchMetrics` from `safeAreaInsets.top` + `auxiliaryTopLeftArea`/`auxiliaryTopRightArea`
  and per-style `HUDLayout`: Notch Island (compact tab under the notch that stretches from notch width to a 320 pt
  pure-black panel flush with the top edge, widest at the top edge with a 14 pt outward/concave shoulder flare per
  side into a 292 pt body, 24 pt rounded bottom corners, a 26 pt waveform strip below the notch and 12 pt text
  underneath), Notch Side (original tab), Capsule (original pill; expands with text). The island panel keeps its
  expanded canvas frame and interpolates the drawn shape (`progress` 0...1) so AppKit never resizes the window
  mid-animation. Non-notch screens fall back to Capsule. The cutout has no pixels, so the island is pure opaque
  black blended with the housing. Shape rule: top corners must curve **outward** (concave shoulders flaring to the
  top edge), never inward like a rounded card, and no rim is drawn around the physical cutout.
- `Sources/Hud.swift` — click-through `NSPanel` HUD: style-driven shape, seven-column dotted waveform,
  transcribing pulse and the live transcript (newest words fitted by adding tokens from the end; committed solid,
  pending dimmed). While active the island always shows a text area: the prompt `Speak…` while recording before
  any preview words (also when Live Transcript is off), live words once they arrive, and `Transcribing…` during
  the final pass; expansion starts on recording mode, not on the first preview word (`applyLayout` keys the island
  target off `mode != .hidden`). Notch Island morphs inside the fixed canvas at 60 fps with a 220 ms ease-out
  expand / 170 ms collapse, anchored at the top edge; the waveform stays anchored just below the notch and the
  text fades and slides in over the last part of the expansion. The pure-black island is accented (clipped to the
  shape) by a voice-reactive amber under-glow behind the waveform (rx 100–124, ry 14–18), a thin flowing ribbon
  through the dots (~64 pt at rest growing to ~168 pt, 1.6–2.8 pt thick), and a very subtle slow diagonal sheen
  across the panel. The seven-column waveform is 3.2 pt base dots on 5.5 pt pitch with peaks up to 26 pt. The
  waveform, glow and ribbon must stay visible at rest (silence, during the `Speak…` prompt) and must not be
  removed or replaced by a rim on the notch cutout; the panel curves only on its outer edges (no inner notch
  outline). On finish/cancel it contracts back into the notch before ordering out. Reduce Motion snaps immediately
  with no animation, drops the sheen/ribbon motion, and keeps a steady glow. `setPreview`/`clearPreview`/
  `reloadPreferences` are main-thread only.
- **Live pipeline threading:** in hybrid mode the session only feeds the preview (`setPreview` throttled by change,
  `commit`/`partial`); at release the session is cancelled without finishing and the full-context pass produces
  the pasted text. In live mode (TinyASR) `finish()` produces the text, falling back to the full-context pass when
  the session is unavailable or empty. With Apple Speech selected, preview still streams through TinyASR, the
  preview session is cancelled at release, Apple Speech produces the final text, and its TinyASR fallback runs on
  `recognitionQueue` too. All tinyasr calls stay on that single serial queue. Cancel drops the session. Late chunks
  carry a session token so they can never leak into the next dictation. Changing Live Transcript mode applies from
  the next dictation; Recording Indicator changes apply immediately.
- `Sources/Setup.swift` / `Sources/AgentPicker.swift` — guided setup with automatic permission restart/resume, and
  visible clickable agent-hook checkboxes used by setup and the agent-hook picker dialog.
- `Sources/Continuation.swift` — sentence join across back-to-back dictations (space + capitalisation rules) and
  `SmartSpacing` (space after the caret's previous character).
- `Sources/CaretSpacing.swift` — Accessibility helpers (`charBeforeCaret`, `focusedWindowTitle`,
  `textBeforeCaret`), used only if the process is AX-trusted.
- `Sources/Sounds.swift` — plays `Resources/sounds/{start,stop,cancel,error}.wav`.
- `Sources/Paster.swift` — clipboard + synthetic ⌘V, clipboard restore, checks posting permission first.
- `Sources/Permissions.swift` — permission handling:
  - macOS 27.3+: System & App Protection Override; `CGPreflightPostEventAccess()` / `CGRequestPostEventAccess()`;
    the preflight re-reads only at launch, so the UI offers a restart.
  - macOS 27.0–27.2: list is "Device Control and Data Access"; earlier: "Accessibility" (`AXIsProcessTrusted`).
  - `Permissions.restart()` relaunches the bundle via `/bin/sh` wait-then-`open`.
- `Sources/Log.swift` — appends timestamped diagnostics to `~/Library/Logs/TinyDictate.log`.
- `Sources/Bench.swift` — `--bench` accuracy benchmark: generates a synthetic corpus with `say` (clean/quiet/noise/
  truncated), can load a JSON manifest of own recordings, computes WER/CER/sentence error rate and latency.
- `Resources/Info.plist` — bundle id `com.caliperdynamics.tinydictate`, executable `TinyDictate`, display name "Tiny Dictate",
  `LSUIElement` (menu bar only), microphone usage description.

## Gotchas

- **Signing and permissions:** ad-hoc signing yields a cdhash-only designated requirement, so macOS resets the
  permission on every rebuild. Sign with a stable identity to keep grants; the app is already signed this way in
  `build.sh` when an identity exists.
- **Models:** to support another language, pick a different `MODEL=` pack from `tinyasr/models/` (or copy an
  uncompressed `.tzf`/`.onnx`/`.tpar` into `build/TinyDictate.app/Contents/Resources/models/` manually) and list
  the model's language codes in the menu via `tinyasr_lang_*`.
- **HUD window frames:** change the panel frame with `panel.setFrame(_:display:)` directly, not
  `NSWindow.animator().setFrame`. While this menu-bar accessory is inactive macOS defers animated frame changes,
  leaving the panel at its old size and clipping live text and the waveform. For Notch Island the panel frame is
  the expanded canvas from the start and the shape animates inside `HUDView.draw` at 60 fps. `--hudtest` should
  stretch the island from the notch immediately with `Speak…` (held ~1 s before the scripted words), show the
  live words, `Transcribing…`, then contract it before hiding.
- **Model files must be uncompressed** when loaded (`tinyasr_load_file` streams the raw `.tzf`).
- **Licence:** Tiny Dictate and tinyasr are GPL-3.0-or-later (tinyasr also has an app-store exception). Keep the
  `LICENSE`, `LICENSES/` and `THIRD_PARTY_NOTICES.md` files with the source and any binary you distribute, and
  point recipients at the corresponding source (this repo and https://github.com/dkaraush/tinyasr).
- Do not commit `build/` or `dist/` (gitignored). `package.sh` is the release artifact builder; release assets are
  published with `gh release create`.
- Read `README.md` for the user-facing install and permission instructions before changing UI strings.
