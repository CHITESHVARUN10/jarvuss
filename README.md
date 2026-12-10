# Jarvis

A macOS assistant for dictation and voice commands. Open apps and projects,
find files, control music and system settings, and run routines from your voice
or keyboard. Speech and intent recognition run on your Mac.

## Features

- Dictate at the cursor with local speech models. A confirmed paste closes the
  dictation pill. If Jarvis cannot insert or confirm the text, a copy card keeps
  the result available.
- Enable optional AI formatting for local English punctuation and casing.
  Jarvis reuses the bundled punctuation model across dictations. Qwen handles
  list and self-correction formatting.
- Control apps, browser tabs, files, projects, Spotify, volume, and displays.
- Combine commands into routines triggered by a phrase.
- Use Apple Speech, Moonshine v2 Medium, or Whisper Turbo for live listening.
- Choose a dark theme, accent color, orb style, glass finish, and readable text size.
- Review command activity and correct misunderstood requests locally.

## Shortcuts

| Shortcut | Action |
| --- | --- |
| **⌘⇧D** | Start or finish dictation |
| **⌘⇧A** | Start or finish a voice command |
| **⌘⇧R** | Restore display visibility |

Live listening starts only when you enable it. You can also type commands in Assistant.

## Getting started

Requires **macOS 26 or later**. Allow microphone access for recording,
Accessibility for text insertion and app control, and Automation when prompted.
Use **Settings → Setup** to prepare models and permissions. Configure project
folders and local services in **Settings → General**.

Spotify uses the native desktop app; no Spotify API key or OAuth setup is needed.
Ollama serves optional answers and complex formatting with
`qwen2.5:1.5b-instruct`. Use **Setup → Ollama** to start the service or pull the
model. Jarvis can start an installed Ollama desktop app on the first refused
interactive request. PostgreSQL activity storage uses the libpq client supplied
by Homebrew PostgreSQL or libpq.

## Speech models

Install alternatives under **Settings → Setup → Optional speech models**.
Under **Voice & Speech → Recognition**, choose a **Shortcut speech model** for both
**⌘⇧A** and **⌘⇧D**, and choose **Live speech** separately. Restart live
listening after changing its model. Set **Whisper idle timeout** on the same
screen to release the loaded model after 15 minutes by default. Enter 0 to
disable timed unloading. The three alternatives release memory at the end of
each shortcut recording.

| Model | Shortcuts | Live listening |
| --- | --- | --- |
| Whisper Large v3 Turbo | Yes, default | Yes |
| Moonshine v2 Medium | Yes | Yes |
| SpeedASR v1 65M | Yes | |
| Fluid Speech Pro | Yes | |
| Apple Speech | | Yes, default |

Moonshine and SpeedASR use English. Fluid Speech Pro by FluidVoice uses a
multilingual ONNX model. The alternatives run locally on Apple silicon.
Shortcut models can decode during breath pauses. Whisper caps new audio at
four seconds per chunk. The alternatives cap it at 20 seconds and use one
second of overlap.
Moonshine also provides partial transcripts during live listening.

## Build

Development requires Xcode with a matching macOS SDK, Rust, CMake, and
Python 3.11+ for model preparation and verification. Python is not required
to run the packaged app.

```zsh
./scripts/package_jarvis_app.zsh --install
```

This builds, signs, installs, and opens `/Applications/Jarvis.app`.
Pass `--speech-models=all` to bundle the three alternatives, or pass a
comma-separated list such as `--speech-models=moonshine,fluid`.
Together the optional weights add about 1.4 GB.

For a UI refresh using existing native speech components:

```zsh
./scripts/package_jarvis_app.zsh --refresh-app --install
```

## Documentation

- [User guide and setup details](docs/user-guide.md)
- [Supported capabilities](dataset/CAPABILITIES.md)
- [Projects and workspace commands](docs/workspace-commands.md)
- [Routines](docs/routines.md)
- [Architecture](docs/architecture.md)
- [Speech diagnostics](docs/speech-diagnostics.md)
- [UI implementation](docs/obsidian-ui-20261109.md)

## Development checks

```zsh
source scripts/macos_toolchain.zsh
swift test --build-system native
```

The app also provides **Settings → About → Command testing** for repeatable
intent, planning, execution, and dictation checks. The tracked runner lives at
`scripts/command-test-runner.html`. The root `htmls/` folder is for local
prototypes. Execution mode performs real
actions. Planning and intent modes are read-only. Open **Speech model
comparison** in the runner to read the same passages into each model, inspect
raw transcripts, and export word errors and shortcut transcription timings.
