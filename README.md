# Jarvis

A macOS assistant for dictation and voice commands. Open apps and projects,
find files, control music and system settings, and run routines from your voice
or keyboard. Speech and intent recognition run on your Mac.

## Getting started

Jarvis is built from source on your own Mac. There’s no notarized download.
You need **Apple silicon**, **macOS 26 or newer**, a full installation of
**Xcode 26 or newer**, an internet connection and about **12 GB free**.
Open Xcode once to finish installing its tools.

In Terminal, run

```zsh
git clone https://github.com/CHITESHVARUN10/jarvuss.git
cd jarvuss
./scripts/setup.zsh
```

Setup checks the Mac, SDK, Rust 1.92+, CMake, Python 3.11+ and disk space.
It lists missing tools together and asks before installing any with Homebrew.
For a read-only check, run `./scripts/setup.zsh --check`. Fix any listed
issues and run setup again. The first build can take several minutes.
It quits any running copy of Jarvis, replaces `/Applications/Jarvis.app`
and opens the verified build.

**Signing is optional.** Without a certificate, the build uses an ad-hoc
signature. macOS can then forget Accessibility after every rebuild. Setup
offers to pause while you create a reusable certificate. In Xcode → Settings →
Accounts, sign in with your [free Apple Account](https://developer.apple.com/support/compare-memberships/).
Select your Personal Team → [Manage Certificates](https://developer.apple.com/documentation/xcode/sharing-your-teams-signing-certificates)
→ **+** → **Apple Development**. Return to Terminal and press Return.
Setup never creates a certificate for you.

### Your first voice command

1. Allow **Microphone** in the guide. Speech recognition runs on your Mac.
2. Optionally allow **Accessibility** to paste dictation and control apps.
   Without it, you can copy dictation from a card. **Screen Recording** lets
   the assistant take a picture of the front app when needed.
3. Download **Moonshine v2 Medium** for English (303 MB) or **Fluid Speech
   Pro** for 25 languages (801 MB). One model is enough.
4. Optionally connect [Codex](https://github.com/openai/codex),
   [Claude Code](https://code.claude.com/docs/en/setup),
   [OpenCode](https://opencode.ai/docs/) or
   [Antigravity](https://antigravity.google/docs/getting-started/?tab=cli).
   Copy the commands into Terminal and sign in through the program itself.
   Choose **Check again**, then select your provider, model and reasoning
   level. Assistant mode stays off until you enable it. When on, it sends
   your requests and visible button names to the selected provider.
5. Press **⇧⌘A**, say “What time is it?”, then press **⇧⌘A** again.

You can skip the guide or quit midway. Reopen it in **Settings → Setup**.
**Extras** there includes Ollama for local answers and complex formatting, and
Spotify for music controls.

### Troubleshooting

- **Accessibility stopped working after a rebuild.** In System Settings →
  Privacy & Security → Accessibility, remove the old Jarvis entry, add the
  current app from Applications and turn it on. Use the same signing
  certificate for subsequent builds.
- **A model download failed.** Check your connection and free space, then
  choose **Resume** or **Try again** in Settings → Setup → Speech models.
  Jarvis keeps partial files and verifies them before use.
- **An assistant isn’t signed in.** Run its sign-in command in Terminal
  and finish the provider’s own sign-in flow. Use a ChatGPT account for
  Codex or a Claude subscription for Claude Code. Choose **Check again**.
  Never paste passwords or tokens into Jarvis.

## Features

- Dictate at the cursor with local speech models. A confirmed paste closes the
  dictation pill. If Jarvis cannot insert or confirm the text, a copy card keeps
  the result available.
- Enable optional AI formatting for local English punctuation and casing.
  Jarvis reuses the bundled punctuation model across dictations. Qwen handles
  list and self-correction formatting.
- Control apps, browser tabs, files, projects, Spotify, volume, and displays.
- Find and open files through Finder, scroll, and control browser videos by voice,
  without a model.
- Let Jarvis click with its own cursor. Your pointer stays where it is. Say “show
  numbers” to number every button, then “click 2”.
- Open the link inside a message: “open that link in Brave”.
- Drag windows and items: “drag this window to the left”.
- Pick files to upload: “select the logo file”, then “click Open”.
- Take screenshots straight to the clipboard, or say “save a screenshot” for a file.
- See everything that is open: “show me all the running apps” opens Mission Control.
- Ask to be told: “tell me when the download is done”.
- Combine commands into routines triggered by a phrase, or say “save that as
  morning setup” after doing something once.
- Keep notes for an app, such as “in Mail, always sign with Best”. The assistant
  gets them only when that app is in front or you name it.
- Undo the last request with “undo that”.
- Get honest results. Jarvis shows a check mark only for an effect it confirmed,
  and says when it could not check. Sending, paying and deleting ask first.
- Turn on live listening and say “Jarvis, …”. Follow-up commands need no wake word.
- Choose a dark theme, accent color, orb style, glass finish, and readable text size.
- Review command activity and correct misunderstood requests locally. History stays
  in one SQLite file on your Mac, with no database to install.

## Things to say

In live listening, start with “Jarvis”. In assistant mode, just talk.

| Say | What happens |
| --- | --- |
| “Open Safari and scroll down” | Opening starts before you finish the sentence |
| “Show numbers”, then “click 7” | Clicks the button with that number |
| “Open that link in Chrome” | Opens the link from the message in front |
| “Go to Downloads” | Opens the folder |
| “Drag this window to the top right” | Holds the title bar and moves the window |
| “Open the only file under Movies” | Opens the file Finder shows under that heading |
| “Move the cursor to the top right”, “a little down”, “click” | Moves Jarvis’s own cursor and clicks there |
| “Select the first three images” | Selects them in a file picker or Finder |
| “Scroll down on the right side” | Scrolls that part of the window, not the sidebar |
| “Take a screenshot” | Copies it, ready to paste |
| “Show me all the running apps” | Opens Mission Control |
| “Tell me when this build is done” | Watches the window and tells you |
| “Save the last 3 steps as focus” | Makes a routine you start with “focus” |
| “Remember for Mail: keep replies short” | Saves a note for that app |

## Shortcuts

| Shortcut | Action |
| --- | --- |
| **⌘⇧D** | Start or finish dictation |
| **⌘⇧A** | Start or finish a voice command |
| **⌘⇧R** | Restore display visibility |

Live listening starts only when you enable it. You can also type commands in Assistant.

## Speech models

Install alternatives under **Settings → Setup → Speech models**.
Under **Voice & Speech → Recognition**, choose a **Shortcut speech model** for both
**⌘⇧A** and **⌘⇧D**. Set **Unload when idle** on the same screen to release
the loaded model after 15 minutes by default. Enter 0 to disable timed
unloading.

| Model | Shortcuts | Live listening |
| --- | --- | --- |
| Fluid Speech Pro | Yes, default | |
| Moonshine v2 Medium | Yes | |
| Apple Speech | | Yes |

Live listening always uses Apple Speech, which macOS runs outside Jarvis.
Moonshine uses English. Fluid Speech Pro by FluidVoice uses a multilingual
ONNX model. Both run locally on Apple silicon and can decode during breath
pauses, with new audio capped at 20 seconds and one second of overlap.

## Build

Development requires Xcode with a matching macOS SDK, Rust, CMake, and
Python 3.11+ for model preparation and verification. Python is not required
to run the packaged app.

```zsh
./scripts/package_jarvis_app.zsh --install
```

This builds, signs, installs, and opens `/Applications/Jarvis.app`.
Pass `--speech-models=all` to bundle both speech models, or pass a
comma-separated list such as `--speech-models=moonshine,fluid`.
Together the optional weights add about 1.1 GB.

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
- [Benchmarks](docs/benchmarks-20261230.md)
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
