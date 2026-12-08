# Language Transcriber

A native macOS app for live, bilingual transcription on calls and meetings. Capture your microphone, the audio from a video call, or both — and see what's being said in two synchronized columns: your chosen non-English language on the left, English on the right.

Built on OpenAI's [Realtime Translation API](https://developers.openai.com/api/docs/guides/realtime-translation). Two WebSocket sessions run in parallel — one targeting English, one targeting the picked language — so the EN and OTHER columns are always row-aligned across the same underlying audio.

## Features

- **Bidirectional live translation** between English and any of ~20 common languages (Portuguese, Spanish, French, German, Japanese, Mandarin, Korean, Hindi, Arabic, etc.)
- **Three audio sources**: microphone, system audio (Zoom / Google Meet / Webex / anything playing through your speakers), or both mixed together
- **Stable scrollback** — the history column is yours to read through without being yanked to the bottom every time a new line arrives; a separate live pane at the bottom shows the current utterance
- **Per-column or per-paragraph copy** to the system clipboard
- **Timestamps and speaker labels**: every row shows when it started, and in Both mode whether it was you (microphone) or them (call audio). Row color means only the speaker (orange = you, teal = them); the language that was actually spoken is in bold
- **Learning mode (Highlight words)**: a switch in the settings strip. Each finished row's key words are colored the same in both columns (pair 1 red, pair 2 blue, and so on), so you can match "llaves" to "keys". The pairs come from one small chat request per row (`gpt-4.1-mini` by default; override with `defaults write com.harnit.LanguageTranscriber settings.highlightModel <model>`), arrive about a second after the row, and are listed under each row in the saved Markdown
- **Autosave + Markdown export**: the transcript is rewritten to `~/Library/Application Support/LanguageTranscriber/Transcripts/` after every row, so quitting or a crash doesn't lose a call; export a copy anywhere from the share button
- **API key stored in the macOS Keychain** (no plain-text disk storage by default)
- **Live diagnostics** — permission badges, bytes uploaded, deltas received, last-frame age — all in the status bar
- **Native Swift Package**, no Xcode project required — `./build.sh` produces an ad-hoc-signed `.app` bundle

## Requirements

- macOS 13 (Ventura) or later
- Xcode command-line tools (`swift --version` should work); full Xcode to run the unit tests (XCTest)
- An OpenAI API key with access to `gpt-realtime-translate`

## Build

```bash
./build.sh
# → build/LanguageTranscriber.app
```

Run the unit tests with:

```bash
swift test
```

They cover the pure logic: row splitting, the spoken-language decision, cell fill, dedup, language-switch labels, word matching for learning mode, Markdown output, auto gain, and the transcript store. No API key or network needed.

The script builds the Swift package, wraps the executable into a `.app` bundle with the right `Info.plist` + entitlements + icon, and code-signs it.

macOS ties Microphone and Screen Recording grants to the app's signature. If an "Apple Development" certificate is in your keychain, `build.sh` signs with it, so the grants survive rebuilds. Without one it falls back to an ad-hoc signature, which changes every build and makes macOS ask for permissions again. Override with `SIGN_IDENTITY="<identity>" ./build.sh`.

## Configure your API key

Open the app, hit **⌘ ,** to open Settings, paste your key, and click *Save to Keychain*. That's it — the key lives in your macOS Keychain under service `com.harnit.LanguageTranscriber`.

If you prefer a file, drop a `config.json` next to the app:

```bash
cp config.example.json build/config.json
# edit build/config.json and paste your OpenAI key
```

Loading order (first hit wins):

1. macOS Keychain
2. `./config.json` (current working directory)
3. `config.json` alongside the `.app` bundle
4. `~/.config/language-transcriber/config.json`
5. `~/.language-transcriber.json`
6. `OPENAI_API_KEY` environment variable

### Config fields

| Field | Default | Notes |
|---|---|---|
| `apiKey` | — | Your OpenAI API key. Strongly prefer the Settings → Keychain path. |
| `model` | `gpt-realtime-translate` | Realtime translation model. |
| `otherLanguage` | `pt` | ISO 639-1 code for the non-English pane. |
| `segmentSilenceMs` | `1500` | "Mid-sentence wait": ms to wait when the text stops mid-sentence (or one side has no text yet) before saving the row anyway. Minimum 1500, since the translation model pauses 0.6-0.8 s inside sentences. Only decides where rows break; the live pane shows text immediately. Adjustable live from the bar under the toolbar. |
| `sentenceFlushMs` | `700` | Shorter wait used once both sides end a sentence. Adjustable live from the bar under the toolbar. |
| `transcriptionModel` | `gpt-realtime-whisper` | Source-language transcription model, run on the English translation session. |
| `detectSourceLanguage` | `true` | Transcribe what was actually said (on the English session). Fills in the spoken-language text (the translation model often returns nothing for the language being spoken), bolds it, and drives the wrong-language warning. |

## Run

```bash
open build/LanguageTranscriber.app
# or drag it into /Applications and launch from Spotlight
```

On first launch macOS will prompt for **Microphone** permission (for Mic and Both modes) and **Screen Recording** permission (for System Audio and Both modes — required by ScreenCaptureKit even though we discard the video). After you grant Screen Recording, fully quit and relaunch the app so the new permission takes effect.

### Tips

- **Use headphones** in Both mode. Without them, your speakers leak the call audio back into your microphone, and the model will transcribe the same utterance twice. A built-in Jaccard-similarity dedup catches most of these, but headphones are the cleanest fix.
- **Pick the language** from the toolbar dropdown. The app remembers your last pick across launches (`otherLanguage` in `config.json` only sets the first-launch default). The Start button shows it as a reminder. You can change it mid-session; the sentence in flight at that moment may be lost.
- **Wrong-language warning**: if a couple of utterances in a row come back in a language that is neither English nor the selected one, a banner offers to switch. Nothing changes until you click.
- **Copy** — column headers have a *Copy* button; right-click any row for per-row copy options.
- **Press Space** to start/stop while the window is focused. Stopping and starting again keeps the transcript; use the eraser button to clear it.
- **Dropped connections reconnect automatically** with backoff, without stopping capture or losing the transcript.

## Architecture

A short tour of `Sources/LanguageTranscriber/`:

| File | Role |
|---|---|
| `TranscriberApp.swift` | `@main` SwiftUI entry; declares the main window + Settings scene |
| `ContentView.swift` | Two-column transcript UI, live pane, status bar, copy actions |
| `TranscriberViewModel.swift` | State + orchestration: connects and reconnects the two sockets, builds rows, decides the spoken language, dedup |
| `RealtimeClient.swift` | WebSocket client for `wss://api.openai.com/v1/realtime/translations` |
| `MicrophoneCapture.swift` | `AVAudioEngine` mic input |
| `SystemAudioCapture.swift` | `ScreenCaptureKit` system audio (macOS 13+) |
| `AudioConverter.swift` | Resamples any input to 24 kHz mono Int16 PCM |
| `AudioMixer.swift` | Sums mic + system PCM streams in Both mode |
| `KeychainStore.swift` | Stores/loads the API key in the macOS Keychain |
| `Config.swift` | Reads `config.json` from the well-known locations |
| `SettingsView.swift` | In-app Settings window (⌘ ,) |
| `Languages.swift` | The dropdown's language list and `displayName` lookup |
| `Permissions.swift` | Live mic + screen-recording permission state |
| `AudioRouter.swift` | Fans captured audio out to both sockets; auto gain for quiet input |
| `Speaker.swift` | Row model (`UtterancePair`), spoken language, You/Them label |
| `SpeakerActivityMeter.swift` | Compares mic vs call-audio levels to label who was talking (Both mode) |
| `TranscriptArchive.swift` | Markdown rendering, autosave and export |
| `TextRules.swift` | Pure text rules for each row: source split, spoken language, cell fill, script filter, dedup, language-switch labels (unit-tested) |
| `WordHighlighter.swift` | Learning mode: aligns key words across the two languages and colors them |
| `SessionRecorder.swift` | Opt-in debug capture of sent audio and server events for replay |

### Top-level files

```
.
├── Package.swift                # SwiftPM manifest
├── Sources/LanguageTranscriber/ # Swift sources (see above)
├── Tests/LanguageTranscriberTests/ # unit tests (`swift test`)
├── Resources/
│   ├── Info.plist               # bundle metadata + permission strings
│   ├── LanguageTranscriber.entitlements
│   ├── AppIcon.icns             # generated by make-icon.sh
│   └── make-icon.sh             # regenerates AppIcon.icns from scratch
├── config.example.json
├── build.sh                     # builds .app bundle
├── package.sh                   # bundles the .app into a shareable zip / dmg
└── README.md
```

## Distributing it

For yourself:

```bash
cp -R build/LanguageTranscriber.app /Applications/
```

For peers, run:

```bash
./package.sh --dmg
```

That produces `dist/LanguageTranscriber-<version>-<date>.zip` and `.dmg`. Since the build is only **ad-hoc signed**, recipients will see Gatekeeper warnings. They can either right-click → Open → "Open Anyway", or strip the quarantine bit with `xattr -cr /Applications/LanguageTranscriber.app`. For a smoother distribution path you'd sign + notarize with a paid Apple Developer ID — PRs welcome on that front (see [CONTRIBUTING.md](CONTRIBUTING.md)).

## Releases

Tagged releases are built and published automatically by GitHub Actions. To cut one:

```bash
git tag v1.1.0
git push origin v1.1.0
```

Pushing any `v*` tag triggers [`.github/workflows/release.yml`](.github/workflows/release.yml), which on a `macos-14` runner:

1. Builds the `.app` (`./build.sh release`)
2. Packages it (`./package.sh --dmg`) into a `.zip` and a `.dmg`
3. Publishes a GitHub Release for the tag with both files attached and install notes (including the Gatekeeper workaround)

The result appears under [Releases](../../releases) with permanent public download links — unlike the per-PR build artifacts, which are collaborator-only and expire after 14 days.

**Versioning:** the version embedded in the asset filenames comes from `CFBundleShortVersionString` in `Resources/Info.plist`. Bump that value before tagging if you want the filenames to track the new version (the git tag drives the Release title; the plist drives the filenames).

**Re-cutting a tag** (e.g. after a fix): move the tag to the new commit and re-push —

```bash
git tag -d v1.1.0
git push origin :refs/tags/v1.1.0   # delete the remote tag
git tag v1.1.0
git push origin v1.1.0
```

### Continuous integration

[`.github/workflows/build.yml`](.github/workflows/build.yml) runs the unit tests and builds the `.app` on every push to `main` and every PR, sanity-checks the signed binary, and uploads it as a run artifact — so reviewers can grab a working build without compiling locally.

## Contributing

PRs and issues welcome — see [CONTRIBUTING.md](CONTRIBUTING.md).

Some ideas to get started:
- Real acoustic speaker diarization (split "remote callers" into individual speakers)
- Acoustic echo cancellation that doesn't break system-audio capture
- Apple Developer ID signing + notarization in the build pipeline
- A menu-bar mode for always-on background transcription
- Export options (Markdown, VTT, plain text) from the toolbar

## License

MIT. See [LICENSE](LICENSE).

Your OpenAI key is yours and stays on your machine. The app talks directly to OpenAI's servers; no transcripts pass through any third-party infrastructure.
