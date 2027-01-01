# Jarvis

Jarvis is a voice assistant for **Apple silicon Macs running macOS 26 or newer**.
Dictate across apps, find files, run routines, or click a button
by voice. Jarvis uses its own cursor, so your pointer stays where you left it.

Speech recognition and basic commands run on your Mac. For requests that need
more context, you can use your own Codex, Claude Code, OpenCode, or
Antigravity setup. [Assistant mode](#assistant-mode-and-privacy) is optional.

**Build from source** with Xcode 26 or newer. There’s no notarized download.
[See the website](https://chiteshvarun10.github.io/jarvuss/) or
[skip to installation](#install-from-source).

## Things to say

Press **⇧⌘A** (Shift–Command–A) once to start a command and again to finish.
Use **⇧⌘D** the same way for dictation.

| Say | What happens |
| --- | --- |
| “Open Safari” | Opens the browser. |
| “Open PDFs in Downloads” | Searches Downloads for PDF files. |
| “Scroll down a little” | Scrolls the page in front of you. |
| “Show numbers”, then “Click 2” | Labels the controls Jarvis can find, then clicks the one marked 2. |
| “Take a screenshot” | Copies the screen to the clipboard. |
| “Save that as morning setup” | Say this after “Open Safari” to make “Morning setup” a [routine](docs/routines.md) that opens Safari. |

For clicks, grant **Accessibility** and say **“Turn on Live control”** first.
Some apps don’t expose all their controls to macOS. Check the number on the
button you want before asking Jarvis to click it. Jarvis asks for confirmation
when it recognizes a sensitive button such as **Send** or **Pay**.

## Install from source

Install the full **Xcode 26+** app and open it once to finish setup. You’ll
need internet access for downloads, at least **12 GB free** on the drive
holding the checkout, and permission to install apps in `/Applications`.

Run these commands in Terminal. Setup quits any running copy of Jarvis,
replaces `/Applications/Jarvis.app`, and opens the new build.

```zsh
git clone https://github.com/CHITESHVARUN10/jarvuss.git
cd jarvuss
./scripts/setup.zsh
```

Setup checks for Rust 1.92+ with Cargo, CMake, and Python 3.11+. If Homebrew
is available, setup asks before installing missing tools. Otherwise, install
the tools it lists and run setup again. To check requirements without
installing anything, run `./scripts/setup.zsh --check`.

If setup asks to pause for a signing certificate, **answer no to continue
with ad-hoc signing**. If you plan to rebuild often, answer yes and follow
the Terminal instructions to create an Apple Development certificate. Reusing
it helps macOS remember Accessibility access.

### Your first voice command

1. In the welcome guide, choose whether to **Save what Jarvis hears**.
2. Select **Allow microphone** and approve the macOS prompt. On **Mac
   controls**, choose **Continue**. Both permissions are optional for this test.
3. Download **Parakeet v2** (English, 464 MB) and wait for
   **Installed**.
4. On **AI assistant**, choose **Continue** without connecting an account.
5. On **Try it**, press **⇧⌘A**, say **“What time is it?”**, then press
   **⇧⌘A** again. Jarvis should show the current time.

To try dictation, click in a text field, press **⇧⌘D**, speak a sentence,
and press **⇧⌘D** again. If Jarvis can’t paste or confirm the insertion,
it shows a card with text you can copy. Check the field before pasting again.

Reopen or resume the guide in **Settings → Setup**.

## Permissions

You can change access in **System Settings → Privacy & Security**.

| Permission | What Jarvis uses it for |
| --- | --- |
| Microphone | Record dictation and voice commands. |
| Accessibility | Paste into the focused field, read controls, and operate apps. Required for Assistant mode. |
| Screen Recording | Take screenshots or share a picture of the front window with your assistant. |
| Automation | Send commands to individual apps such as Spotify. |

Jarvis may also ask for calendar or reminder access to read or add entries,
folder access to find or save files, or Bluetooth access to turn it on or off.

## Speech and hands-free use

Both shortcuts use Parakeet v2, which understands English and runs on your Mac’s
Neural Engine.

For hands-free commands, turn on **Live listening** and say **“Jarvis, open
Safari”**. Say **“Jarvis, stop listening”** to turn it off. Live listening
uses Apple Speech on your Mac. Choose a supported **Live listening language**
under **Voice & Speech → Recognition**.

## Assistant mode and privacy

**On your Mac.** Jarvis always keeps usage totals. Turn off **Save what Jarvis
hears** in the guide or under **Settings → General → History & services → History**
to keep new spoken requests out of history and the command and intent logs
on disk. Jarvis separately keeps the latest dictation
under **Voice & Speech → Dictation → Last dictation**. Review diagnostics
before sharing them, especially if you enabled **Dictation diagnostics**.

**With an assistant.** Install and sign in to your chosen command-line program
through Terminal. In the guide, choose **Check again** and select the provider.
You can change it later in **Settings → General → Assistant behavior → Assistant**.

Turn on **Assistant mode** at the top of the window to speak without saying
“Jarvis”. Speech that sounds like a request can reach the provider even if
you’re talking to someone else. Say **“Exit assistant mode”** when you’re done.

The provider receives requests and visible button names. Text you dictate with
“type …” or “write …” (eight words or more) also goes to it, so it can correct
the grammar before Jarvis types it. When it needs more
context, Jarvis asks before sharing screen text or a picture of the app in
front. Approval lasts until you turn off Assistant mode. **Share the
screen without asking** in Assistant behavior skips that prompt.

## Troubleshooting

- **Setup can’t find the SDK.** In Xcode → Settings → Locations, select
  Xcode 26 or newer under **Command Line Tools**. Rerun `./scripts/setup.zsh`.
- **A speech download stopped.** Check free space and your connection, then
  choose **Resume** or **Try again** in **Settings → Setup → Speech model**.
- **Pasting or clicking stopped after a rebuild.** In System Settings →
  Privacy & Security → Accessibility, remove the old Jarvis entry, add the
  current copy from Applications, and turn it on.

## How it works

```mermaid
flowchart TD
    App["Swift app"] --> Speech["Rust speech core"]
    Speech --> Models["Local speech model on the Neural Engine"]
    App --> Commands["Rust command core"]
    Commands --> Intent["Cue, the command model"]
    App -.-> Assistant["Optional assistant provider"]
```

Swift handles the interface, permissions, and macOS actions. For shortcut
recordings, the [Rust speech core](stt-core/src/alternative.rs) captures audio
and uses a small [Swift helper](scripts/speech-runtime/recognize.swift) to transcribe it.

The [command planner](Sources/JarvisMacOS/Commands/ActionPlanner.swift) tries
[Rust rules](rust-core/src/planner.rs) first. If none match, it uses the
built-in command model, **Cue**, or, in Assistant mode, the selected
provider. In Assistant mode a second small model, **Scout**, spots plain commands
so they need not wait. See [all models and their names](docs/models.md).

## Build and test

To build a signed app in `.build/Jarvis.app` without installing or opening it,
run the packaging script from the repository root. It builds both Rust
frameworks required by the Swift package.

```zsh
./scripts/package_jarvis_app.zsh --no-open
```

After packaging or running setup, run the Swift and Rust tests from the same
directory.

```zsh
source scripts/macos_toolchain.zsh
swift test --build-system native
cargo test --locked --manifest-path rust-core/Cargo.toml
zsh scripts/test_stt.zsh
```

Python 3.11+ is used for builds, training tools, and tests. The app never
runs Python.

For command changes, go to **Settings → About → Advanced → Command testing → Open full
runner**. Use **Plan only** to inspect a command. **Execute** performs real
actions on your Mac.

- [User guide and full test list](docs/user-guide.md#development-checks)
- [Architecture and command routing](docs/architecture.md)
- [Windows, tabs, and projects](docs/workspace-commands.md)
- [Speech diagnostics](docs/speech-diagnostics.md)
- [Benchmarks](docs/benchmarks-20261230.md)

## License

[Apache License 2.0](LICENSE.md). You may use, change and share Jarvis, also in a fork or
a project of your own, as long as you give credit. When you pass it on, the license asks you to:

- keep [NOTICE](NOTICE) and [LICENSE.md](LICENSE.md),
- keep the copyright notices in the code, and
- say which files you changed.

A line in your README is the easiest way to show it:

> Based on [Jarvis](https://github.com/CHITESHVARUN10/jarvuss) by CHITESHVARUN10, Apache License 2.0.

The speech, punctuation and command models and the
bundled libraries keep their own licenses. Parakeet TDT 0.6B v2 (NVIDIA,
converted to Core ML by FluidInference) is used under [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/).
