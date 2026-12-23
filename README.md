# SpeechToText

A small macOS menu bar app for dictation. Press a global shortcut, speak, press it
again, and the transcript is pasted wherever your cursor is: a text editor, a
browser field, a chat window, a terminal.

Transcription runs on [Groq](https://groq.com)'s hosted Whisper model. An optional
"assisted" mode also sends the transcript to a language model that rewrites it
(as an email, a prompt or a piece of code, for example) before pasting.

> [!NOTE]
> **This is an experiment in AI-assisted software development.** Almost all of
> the code, tests, build scripts and documentation were written by AI coding
> agents, guided step by step by a human through agent skills and structured
> workflows. See [About this project](#about-this-project).
> It works on my machine, but it is not a polished or supported product.

## Features

- **Three dictation modes**, each with its own global shortcut:

  | Mode | Default shortcut | What it does |
  |---|---|---|
  | Standard | `⌘F9` | Press to start, press again to stop (max 2 minutes). The audio is transcribed and pasted at the cursor. |
  | Continuous | `⌘F10` | For long dictation, with no time limit. The app detects pauses (about 1.5 s of silence), transcribes each chunk and pastes it as you go. |
  | Assisted | `⌘F11` | Max 5 minutes. The transcript goes to an LLM that picks one of your **AI Actions** by looking at how you open the dictation, applies that action's prompt and pastes the result. |

- **AI Actions** you can edit in Settings. Each one has an *activation description*
  (when to use it) and a *prompt* (what to do). Three come preconfigured: Email,
  Prompt and Code. If no action clearly matches, the text is just cleaned up.
- **Floating overlay** showing the current state (recording, timer, transcribing,
  pasted, errors). It never takes focus from the app you are typing in.
- **Paste that keeps your clipboard.** The app sends a native `⌘V` to the
  frontmost app and puts your previous clipboard back afterwards. If paste is not
  possible, **Paste Last Transcript** in the menu lets you insert the text later.
- **Local history.** Transcripts are kept in a SQLite database on your Mac. The
  audio of a dictation is deleted as soon as its transcript is saved. If
  transcription fails, the audio is kept, and it is removed at launch once it is
  more than 24 hours old. You can wipe everything from Settings.
- **API key in the macOS Keychain**, never in plain-text files.
- Menu bar only: no Dock icon, launch at login available.

## Things to know before you try it

- **The transcription language is hard-coded to Italian** (`language=it` in
  `Sources/DictationAdapters/Transcription/GroqTranscription.swift`). The default
  AI Actions, the LLM's system prompt and a few Settings labels are also in
  Italian. Change these if you dictate in another language.
- **Your audio leaves your Mac.** Recordings are uploaded to Groq for
  transcription, and in assisted mode the transcript is sent to Groq again for
  text generation. Read Groq's terms and privacy policy before using it with
  anything sensitive.
- You need your own **Groq API key** (free tier available at
  [console.groq.com](https://console.groq.com)).

## Requirements

- A Mac with **Apple silicon** (arm64)
- **macOS 26** or later
- **Xcode 26** or later (Swift 6.2 toolchain)
- A Groq API key

## Getting started

```sh
git clone https://github.com/gncvalente/speech_to_text.git
cd speech_to_text

make doctor        # check the toolchain; installs or changes nothing
make build         # build in release mode and assemble dist/SpeechToText.app
make run           # launch the app (a microphone icon appears in the menu bar)
make permissions   # open the Microphone and Accessibility privacy panes
```

Then open **Settings…** from the menu bar icon, paste your Groq API key and press
**Save Key**. Put the cursor in any text field, press `⌘F9`, speak, and press
`⌘F9` again.

The app needs two macOS permissions:

- **Microphone**, to record what you dictate.
- **Accessibility**, to paste the transcript into the frontmost app.

Without Accessibility the transcript stays available through
**Paste Last Transcript**.

To copy the app into `/Applications`, run `make install`.

### Code signing and permissions

By default the bundle is signed **ad hoc**. macOS ties privacy permissions to the
signature, so after a rebuild you may have to grant Accessibility again. To avoid
this, build with a stable signing identity:

```sh
security find-identity -v -p codesigning     # list the identities you have
make build SIGN_IDENTITY="Apple Development: Your Name (TEAMID)"
```

`make run` reuses the existing bundle and only builds if none exists, so normal
launches keep their permissions.

## Make targets

| Target | Description |
|---|---|
| `make` / `make help` | List all targets. Builds nothing. |
| `make doctor` | Check prerequisites without changing anything. |
| `make setup` | Resolve Swift package dependencies (once). |
| `make build` | Build in release mode, assemble and sign `dist/SpeechToText.app`. |
| `make run` | Launch the signed app in the background. |
| `make test` | Run the test suite (offline, no permissions needed). |
| `make permissions` | Open the Microphone and Accessibility settings panes. |
| `make diagnose-permissions` | Print the real Accessibility and event-posting status of the signed app. |
| `make check-paste` | Check that `⌘V` delivery works, using a temporary editor. |
| `make install` | Copy the app into `/Applications`. |
| `make clean` / `make distclean` | Remove build products (and resolved dependencies). |

## Configuration

Most options are in the **Settings** window: the three shortcuts, the AI Actions,
launch at login, permissions, the API key and clearing the history.

The transcription model defaults to `whisper-large-v3-turbo`. To use another Groq
Whisper model:

```sh
defaults write com.giancarlovalente.speechtotext groq_model_identifier whisper-large-v3
```

Assisted mode uses `openai/gpt-oss-120b` on Groq.

Data lives in `~/Library/Application Support/SpeechToText/`: `history.sqlite`
holds transcripts and `clips/` holds audio that has not been transcribed yet.

## How it works

The code follows a **ports and adapters** (hexagonal) design, split into three
Swift package targets:

```
Sources/
├── DictationKit/        Core domain, Foundation only
│   ├── DictationCoordinator.swift   the state machine: idle → recording → transcribing → idle
│   ├── Audio/PauseDetector.swift    adaptive noise floor and pause detection for continuous mode
│   ├── Entities/                    Dictation, modes, key combinations, failures…
│   └── Ports/                       protocols for audio, transcription, generation, store, delivery…
├── DictationAdapters/   Concrete implementations of the ports
│   ├── Audio/           AVAudioEngine capture → 16 kHz mono AAC clips
│   ├── Transcription/   Groq Whisper (multipart upload)
│   ├── Generation/      Groq chat completions for assisted mode
│   ├── Hotkey/          Carbon global hotkeys
│   ├── Delivery/        pasteboard snapshot/restore and native ⌘V
│   ├── Secrets/         Keychain
│   └── Store/           SQLite via GRDB
└── SpeechToText/        SwiftUI/AppKit shell: menu bar, overlay panel, Settings
```

A dictation flows like this:

1. A Carbon hotkey fires and the app toggles the coordinator.
2. Audio is captured into a local clip. In continuous mode the `PauseDetector`
   watches audio levels and cuts a chunk at each pause.
3. The clip is uploaded to Groq and the transcript is saved to SQLite.
4. In assisted mode the transcript and your AI Actions go to the LLM, which picks
   an action and returns the final text.
5. The text is pasted into the frontmost app, and the clipboard is restored. The
   app picks the target when you stop dictating, or after each chunk in
   continuous mode.

`AppComposition.swift` is the only place where the core, the adapters and the UI
are wired together. The core has no dependency on Apple UI frameworks, so it can
be tested on its own.

### Tests

```sh
make test
```

About 250 tests written with **Swift Testing**. They use fakes for every port and
recorded Groq responses (`Tests/Fixtures/`) for the error paths, so they run
offline and need no microphone, Accessibility permission or API key.

## About this project

SpeechToText started as a personal **test of AI-assisted development**: could a
real native macOS app, with audio capture, global hotkeys, Accessibility-based
paste, a local database and tests, be built mostly by AI agents?

The human role was closer to product owner and reviewer than to programmer:

- describing what the app should do and how it should feel;
- running agent **skills** and structured workflows for planning (requirements,
  architecture decisions, user stories) and for implementing, reviewing and
  testing the code story by story;
- trying the app on a real Mac, reporting what broke and deciding what to fix.

The AI agents wrote the Swift code, the test suite, the Makefile and this README.

Things to keep in mind:

- The code has not been audited. It may contain bugs, odd design choices or
  security problems that a careful human review would catch.
- It is shared as a learning artifact and a reference for people curious about
  AI-assisted workflows, not as a maintained product. Issues and pull requests are
  welcome, but there is no promise of support.

## Disclaimer

This software is provided **"as is", without warranty of any kind**. Use it at
your own risk. You are responsible for your Groq account, its costs and the data
you send to it. This project is not affiliated with or endorsed by Groq or Apple.

## License

Released under the [MIT License](LICENSE).
