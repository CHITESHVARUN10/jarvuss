# Jarvis user guide

A local-first macOS assistant: talk to it, and it types, opens, searches, plays,
controls, and answers — with the speech model, the language models, and the
intent router all running on your Mac.

Requires **macOS 26.0 or later**. For the local speech and language models,
16 GB RAM or more is recommended; 24 GB gives more room for other apps.

Three ways in:

| Shortcut / phrase | What it does |
|:---|:---|
| **⌘⇧D** — dictate | Record and finish dictation. Jarvis pastes into the focused editable field or shows text you can copy. |
| **⌘⇧A** — action | Push-to-talk command execution ("open chrome, play lofi on spotify"). |
| **"Jarvis …"** — wake word | Hands-free: say the wake word and the command in the same breath. |

Command walkthrough and examples: **[practice.md](../practice.md)**.
Capability reference and requirements: **[dataset/CAPABILITIES.md](../dataset/CAPABILITIES.md)**.

For repeatable tests without speaking, open **About → Command testing → Start
test runner**. The local [runner](../scripts/command-test-runner.html) provides editable
commands, sequential runs, results, your Pass/Fail verdict, notes, and JSON export.
Start it from Jarvis; opening the HTML file directly cannot control the app.
Test mode stays off unless enabled, and **Stop test mode** closes its listener.
Launching the app with `--test-mode` also enables the local API without opening a browser.

The four modes are **Execute** (the normal typed-command queue and real actions),
**Plan** (routing without execution), **Intent** (the learned model directly),
and **Dictation** (format/polish text without pasting). Intent requires the installed
router model.
These tests bypass speech recognition. They do not test microphone access or
recording shortcuts.

Agents and terminal users can use the same session through the standard-library CLI:

```sh
python3 scripts/test_commands.py status
python3 scripts/test_commands.py run "play music on Spotify" --mode plan
python3 scripts/test_commands.py run "play music on Spotify" --mode execute
python3 scripts/test_commands.py run "shuffle my liked songs" --mode intent
python3 scripts/test_commands.py run "hello world" --mode dictation
python3 scripts/test_commands.py list
python3 scripts/test_commands.py review RUN_UUID fail --notes "No audible playback"
python3 scripts/test_commands.py export /tmp/jarvis-command-tests.json
```

Execute affects the Mac and connected services; Plan and Intent never execute.
The runner binds only to `127.0.0.1` with a per-session token, and serializes tests
through the app queue. Test results, timings, request IDs, action messages and
reviews are saved to `~/Library/Application Support/Jarvis/testing/runs.jsonl`
(`JARVIS_DATA_DIR/testing` when overridden). The app result and human verdict
are separate: API success does not replace checking the observed behavior.
Tests are excluded from normal command statistics and the automatic training
harvest. Logs/exports may contain private commands and file paths; review them
before sharing. Stopping/cancelling cannot undo completed actions.

---

## What it can do today

**Voice & dictation**
- **Manual-start listening**: nothing is captured at launch. Tap the orb — or just press ⌘⇧D / ⌘⇧A; a hotkey press is itself the manual start. Shortcut recordings use their own native capture without starting the continuous VAD/wake-word engine.
- **One-shot microphone lifecycle**: the second shortcut press ends recording and releases its microphone before transcription/polish completes. Pressing the shortcut on a result card closes it; during processing it cancels. Closing a pill cancels pending model/permission starts and discards late results. Live listening remains on only when explicitly started with the orb.
- ⌘⇧D dictation with WISPR-style formatting: deterministic rules (fillers, stutters, self-corrections, punctuation, casing, `25%`, `3pm`) with an optional punctuation model and spoken lists (Voice & speech → Dictation → AI formatting, off by default).
- **Insert at cursor**: Jarvis checks for an editable field before sending Paste and reads it back when the app exposes its text. A confirmed paste closes the pill immediately. If insertion is disabled, no editable field is focused, Accessibility is missing, or Jarvis can’t confirm the result, the copy card shows the final text. **View original** exposes the raw transcript when enabled. Set **Copy card duration** to 1–10 seconds in **Voice & Speech → Dictation**. You can undo a confirmed paste with **⌘Z** in the destination app.
- **Last dictation is kept across restarts**: Voice & speech → Dictation shows the latest formatted transcript with the original available on demand — and only that pair. A new dictation immediately and unrecoverably replaces the previous one (no history by design).
- **Dictation diagnostics (dev)**: Settings → General → Advanced → Command safeguards → *Dictation diagnostics* writes one JSONL line per dictation — raw input, rules and final text, and the timing breakdown (wall, speech, STT, rules, polish, insert) to `~/Library/Application Support/Jarvis/logs/dictation_dev.jsonl`.
- **Live speech**: say "Jarvis" and a command. After it runs, the follow-up window (Assistant behavior → Voice → Follow-up window) accepts more commands without "Jarvis". Assistant mode is separate and needs no "Jarvis". Say "Jarvis" alone and Jarvis waits up to eight seconds for the command. "Jarvis, stop listening" turns the microphone off. Live listening always uses Apple Speech on this Mac; set its language in **Voice & Speech → Recognition**, where you also choose the model for ⌘⇧D and ⌘⇧A.
- **Display safety and rescue**: Jarvis clamps hardware brightness to at least 10%, external contrast to at least 20%, and software dimming to a nonzero floor. These guards apply to sliders, commands, and legacy combined dimming. They cannot prevent another app from blacking out a screen. With Jarvis running, **⌘⇧R** requests immediate display recovery without a microphone, model, backend, or visible dialog. Alternatively press **⌘⇧A**, say **“Restore my display”** (or **“Screen rescue”**), then press **⌘⇧A** again. Only whole recovery phrases trigger it; ⌘⇧D remains text-only. Recovery restores ColorSync gamma, requests 60% brightness and 50% external contrast on all detected displays, and asks a running BetterDisplay to remove software dimming and suspend software image adjustments. Re-enable those adjustments in BetterDisplay when ready. BetterDisplay is optional: Jarvis builds, launches, and uses native recovery without it. If BetterDisplay is absent or not running, its integration is skipped without launching it or waiting for a response. If you use BetterDisplay, its notification integration must be enabled (Settings → Application → Integration); timeouts/unsupported controls are reported rather than claimed successful. Settings → General → Display safety provides the same recovery button and shortcut status. Jarvis does not change display values automatically at launch.

**Command execution (⌘⇧A or "Jarvis …")**
- Native windows/tabs and saved projects: “open a new tab in Brave”, “open a new VS Code window”, “open my portfolio project in Terminal”, and “open it in VS Code”. Configure roots and aliases in Settings → General → Project locations. See [workspace commands](workspace-commands.md) for supported apps, permissions, and examples.
- Apps: open/close with fuzzy matching and aliases ("get her desktop" → GitHub Desktop).
- Files & folders: create files/folders in `~/Documents/Jarvis`, move, and **explore** — "how many files are in my downloads folder", "what is the latest ppt I have", "open the most recent pdf in downloads", "how much space do my pdfs take" (count, folders, list, largest, oldest, newest, total size, open newest/oldest).
- Media & system: Spotify playback (play/pause/next/previous, by song, playlist, liked), volume, mute, display brightness (DDC + software), display modes.
- Spotify shuffle: “shuffle my liked songs”, “play my Gym playlist on shuffle”,
  “play a song from my light songs, shuffle it”, “shuffle it”, and “turn shuffle
  off”. Explicit “play … in order” disables shuffle for that collection.
  Playback and shuffle use Spotify's native macOS scripting interface, with
  local player-state readback. Play/pause/next/previous and standalone shuffle
  work without the helper or Spotify OAuth. Allow Jarvis under System Settings
  → Privacy & Security → Automation → Spotify when prompted.
  Song/playlist names use exact links exposed by Spotify’s local search UI;
  Liked Songs uses its specifically labelled native play control. These require
  Accessibility permission and an English Spotify interface. Lookup failures do
  not play a similar or unrelated result. No API keys, OAuth or helper are used.

- Active-output volume: “increase the sound by twenty-five percent”, “volume
  down by 15”, “set volume to forty percent”, “mute”, “unmute”, and “what is
  the current volume level”. Amounts are percentage points; “increase volume
  to 40” is absolute. Native commands work without a model, backend,
  BetterDisplay or BlackHole. Each command reads the current default media
  output, checks writable Core Audio controls, preserves channel balance, and
  confirms readback. The response names the output and its observed level.
  **Settings → General → Sound** shows the current output, volume slider, mute/unmute,
  refresh and a macOS Sound settings link. It shares the voice-command controller
  and refreshes while the page is active. A change of output during a slider
  action is detected before applying it to another device.
  Hardware mute preserves gain; devices without mute use a per-device,
  in-memory volume bookmark. Repeated mute preserves that bookmark. Without
  a bookmark, unmute never invents a louder level. Aggregate/multi-output
  devices and outputs without usable native controls (including many HDMI,
  DisplayPort and fixed-level DAC outputs) report a limitation. Jarvis does
  not change audio routing, capture system audio, or fall back to an unrelated
  monitor. If the output changes mid-command, the command stops and reports
  any possible partial change. The 116 volume training examples and 28 held-out
  evaluation examples are prepared for a later run; no volume training or model
  replacement has been performed. See Apple's [device volume guidance](https://developer.apple.com/library/archive/qa/qa1016/).
  Software attenuation for fixed-level devices is a separate pipeline; Apple's
  [Core Audio taps](https://developer.apple.com/documentation/coreaudio/capturing-system-audio-with-core-audio-taps)
  require system-audio permission, as does BetterDisplay's
  [software audio controller](https://betterdisplay.pro/guide/interface-reference/settings/displays/display/device-control/software-audio/).
- **Direct Mac commands** (no model, no internet):
  - Files, shown in Finder: “open the resume file in downloads”, “open the PDF I
    downloaded today”, “open the report from last week”, “show the invoice in
    Finder”, “move the resume to desktop”, “rename this file to Final draft”.
    Jarvis opens a single clear match. Several matches open in Finder with a
    numbered list, so “open the second one” works. It never moves or deletes a
    file when more than one fits.
  - Windows and apps: “put Chrome on the left half”, “minimize this”, “move this
    window to the other screen”, “hide Slack”, “force quit Preview”.
  - Page and keyboard: “scroll down a little”, “scroll more”, “go to the top”,
    “new tab”, “reopen the closed tab”, “copy that”, “type …”, “press command S”.
  - Tabs and links: “go to the YouTube tab”, “first tab”, “open the link called
    Pricing”. When several tabs match, say it again for the next one. Saying the name
    of a button, such as “not now”, clicks it when it is on screen.
  - Forms: “set the country to India”, “choose Large for the size”, “tick the terms
    box”, “untick the newsletter”, “set the start date to 10 September 2026”, “enter
    30 as the quantity”. Jarvis picks the real entry of a drop-down list. A
    one-time code you say is typed on this Mac after you confirm it; it is not sent to
    the assistant or kept in the log. Passwords and card numbers are never filled in.
  - T3 Code: “scroll down in the threads section”, “open the stats page”, “send
    the prompt now”.
  - Video in Safari or a Chromium browser: “skip 10 seconds”, “go back 30
    seconds”, “pause the video”, “mute the video”, “skip the ad” (only when the
    site shows its Skip button). “Go to 20 minutes”, “go to the middle of the
    video” and “skip 20 minutes” click the video’s own timeline with Jarvis’s
    cursor and need no browser setting. Playback speed and captions need the
    browser’s **Allow JavaScript from Apple Events** setting (Chrome and Brave:
    View → Developer; Safari: Settings → Developer). Without a video, skipping
    applies to Spotify.
  - Chats: “open WhatsApp and open Sam’s chat”. Jarvis opens one clear match and
    never types or sends.
  - Reminders and calendar: “remind me to call mum at 5”, “show overdue
    reminders”, “what’s on my calendar tomorrow”, “am I free at 3”, “add dentist
    on Friday at 4 to my calendar”. The reply gives the exact time it used.
  - Notes, tabs and maps: “make a note saying …”, “find my note about …”,
    “switch to the GitHub tab”, “directions to …”, “find coffee near me”.
  - Work: “draft an email to Sam about the invoice” (never sent), “next slide”,
    “go to line 40” in VS Code, “show running containers”.
  - System: screenshots, lock, sleep, dark mode, Wi-Fi, Bluetooth, empty Trash,
    timers, storage, memory, battery, arithmetic.
- **Confirmation**: deleting, emptying the Trash, force quitting, restarting,
  pressing Return in a messaging app, and buttons such as Send, Pay or Delete
  show a card first. Click it or say “Jarvis, yes”. No answer within 20 seconds
  means no. During live listening, a bare “yes” from the room is ignored. Jarvis
  never types into password fields.
- **File windows** (the box that asks what to open, upload or save): “go to
  Downloads”, “select the fourth and fifth image”, “no, the first two”, “upload
  notes.pdf”, then “yes”, “upload them” or “open”. “Cancel” closes it. While the
  window is in front, these words work without a model and never open Finder.
- **Placing windows**: “put WhatsApp in the bottom left”, “drag this window to the
  right”. Jarvis uses [Perch](https://github.com/CHITESHVARUN10/Perch) or
  Rectangle when one is running, and places the window itself otherwise.
- **Yes**: when the assistant stops before a step such as Send or Upload, its
  cursor waits on that button and “yes” presses it at once. Buttons that send,
  pay or delete need “Jarvis, yes”, so talk in the room can’t approve them.
- **Assistant mode**: a separate mode beside live listening. Turn it on at the
  top of the Jarvis window, or say “Jarvis, assistant mode”. The microphone,
  Jarvis’s own cursor and your AI assistant start together, and you just talk
  without saying “Jarvis”. Requests with a direct command still run at once; the
  rest go to your own subscription.
  - In Settings → General → Assistant behavior → Assistant, choose Codex, Claude Code,
    Antigravity or OpenCode, with a model and reasoning level for each. Low
    reasoning answers soonest. Install the program and sign in to it first.
  - The mark at the top of the screen shows the words it hears. Speech that sounds
    like a request is sent, even if you were talking to someone else; other talk is
    ignored. Say “Jarvis” first to send something it ignored.
  - “Stop listening” or “exit assistant mode” ends it. It also ends after five
    quiet minutes. Set **Turn off when quiet** to 1–30 minutes under Assistant
    behavior → Assistant. Live listening resumes if it was on before and needs
    “Jarvis” again.
  - “Write …” and “type …” may be long: Jarvis waits through your pauses, hears
    the words again with the local Parakeet model when it is installed, and the
    assistant corrects the grammar before they are typed.
  - Jarvis reads the names of the controls in front while you are still
    speaking. That list stays on this Mac until a request needs the assistant.
  - It remembers recent requests. “New conversation” starts again.
  - It works in steps. Each step runs while the next is still being written. If
    one fails, the rest are skipped and the assistant tries another way.
  - Clear commands (open an app, scroll, type in the search box, switch to a tab)
    run directly. Everything else goes to the assistant, and so does a direct
    command that finds nothing.
  - It can read the text on screen and look at a picture of the front window, for
    icons without names, images and layout. It asks first; one yes lasts until
    assistant mode is off. “Share the screen without asking” under
    Assistant behavior → Assistant skips the question. Pictures need the Screen Recording
    permission, are never saved by Jarvis, and are not taken of a screen that
    shows a password field, code or key.
  - The orb at the top centre of the screen shows the words it hears, the step it
    is on and the answer. Its white button stops what is running. When nothing
    runs, it pauses the microphone: assistant mode stays on, **Listen** goes on
    and **×** turns the mode off. “Pause listening” does the same. Clicking,
    scrolling or typing yourself also stops a request; moving the mouse does not.
  - “Undo that”, or the Undo button beside the answer, takes back the last request:
    typed text, a new tab, moved or renamed files, an opened app, volume,
    brightness, drawings and window moves. It works for ten minutes. Sent
    messages and closed windows cannot be taken back, and Jarvis says so.
  - “Start scrolling” or “keep scrolling down slowly” scrolls until you say “stop”.
    “Faster” and “slower” change the speed. A click, a key, your own scrolling or
    the end of the page also stops it.
  - It remembers what it marked or clicked: after “mark the search bar”, “click it”
    works at once, without the assistant.
  - It knows which text box is active and what is selected, and can copy and paste.
    It asks before pasting something that looks like a password or key, or when
    you did not mention pasting.
  - “Open the fifth video” counts the ones you can see, from the top left. “Number
    the videos I can see” puts a number on each, and “open number 3” opens it.
  - “Type here” types everything you say, over pauses, until you say “stop typing”,
    change to another app or text box, or are quiet for a minute. “New line”,
    “scratch that” and “send” work meanwhile; sending asks first. Say “Jarvis, …”
    to give another command. A long “type …” also waits a few seconds for more.
  - “Close the settings page” or “close this” closes that panel, dialog or menu and
    leaves the app open. “Which tabs are open?” lists the browser’s tabs, and “close
    the GitHub and YouTube tabs” closes them by name. “Close all the other tabs”
    keeps the one in front. “Go back” in a tab that a page opened closes it and
    returns to the tab before. On a page of search results, “open the first link”
    opens the first result, never the logo, a menu or an advertisement.
  - After a click opened a menu, name what is in it: “open my profile picture”,
    then “account”. Jarvis looks there first, before apps with a similar name.
    “Open my profile” clicks through that menu by itself.
  - “Take a screenshot” copies the screen, with its marks and without the orb, so you
    can paste it anywhere. “Save a screenshot to the desktop” makes a file instead.
  - “List the Wi-Fi networks” writes the list on a card you can drag, copy or close.
  - “Point at every element and tell me what it does” puts a number on each important
    part and explains the numbers on a card. “Click 3” then clicks that one.
  - “Search …” uses the search field of the app in front; in a browser it searches
    the web, in Finder your files and in Spotify its music. Naming a place always
    wins: “search for invoices in Finder”, “search Spotlight for calculator”,
    “search for shoes on Google”. “The first option” after that means the first result.
  - Jarvis’s cursor sets off while you are still naming a button it can see. It only
    clicks once the sentence is finished.
  - A pause in the middle of a request is fine, and “no, I meant …” corrects it.
    Within half a minute of a request, short remarks may be sent to the assistant
    too, which ignores what was not meant for it.
  - When it asks before a risky step, press Tab to allow it or Esc to cancel.
    Some apps give no names for their buttons, such as the canvas of a paint
    program. There it asks once, “Always let Jarvis click and draw in …?”, and then
    never again for that app or site. Sending, deleting and paying still ask every
    time. Settings → Assistant behavior lists the allowed places and forgets them.
  - “Open Jarvis” brings up the Jarvis window.
  - It can draw, write by hand, highlight, underline, circle, point arrows and put
    up speech bubbles: “draw a cat”, “highlight the second heading”, “where do I
    change the font?”. Everything drawn goes when you scroll, move the window, or change
    the tab, window or app. Before that, say “remove the cat” or “clear the
    drawing”. Mention the tools to draw in the app itself instead: “draw a house
    using the tools of the canvas”, “make the canvas wider”.
  - It works by computer use: with each request your provider gets a picture of the
    app in front, and a new one when the screen looks different. It can enlarge a
    small part, and checks the result in a picture before it says “done”. Jarvis asks
    once before it shares pictures; **Settings → Assistant behavior** turns that off.
  - Speak while it works: “no, make it red” or “also add a tree” changes the running
    task, volume, music and brightness work beside it, and “stop and open YouTube”
    stops it first.
  - **Prompt mode**: “prompt mode”, “write a prompt in T3 Code telling …” or “record a
    prompt”. From then on your words are the prompt and never commands. They are
    transcribed on this Mac; when you say “done” or stop talking, Jarvis
    removes “um”, “uh” and repeated starts, adds punctuation and capital letters, and
    puts the text into the box at once. “Point one … point two”, “bullet point”, “new
    line” and “new paragraph” are laid out. End with “tidy it” instead of “done” to let
    the assistant you chose rewrite it first, which takes a few seconds. It is never sent for you. While the assistant works, or without a text box,
    the prompt is copied instead. “Discard it” drops it, “scratch that” removes the last
    part, and “Jarvis, …” gives a command in between. ⌘⇧D dictation is separate.
  - Web requests open in your default browser, unless you name another or one is in front.
  - It writes documents with real headings, lists, tables and charts in Google Docs,
    Word, Pages and Notes: “create a sales report template with tables and graphs”.
    Charts arrive as pictures.
  - Removing text or a drawing is allowed. Shell commands and deleting files,
    folders, disks or apps are blocked, and it does not work in terminal apps.
  - The assistant has no tools of its own; Jarvis checks and runs every step, and
    the same confirmations apply. Your request and the names of buttons in the
    front app are sent to that program’s provider, and so are text and pictures you
    allow it to see; password fields are skipped.
- **Quick control**: these need no model. Clicking and dragging items need Live
  control.
  - “Show numbers” numbers every button and link you can see; “click 2” uses one.
    Jarvis also shows numbers when two things share the name you said.
  - “Open that link”, “open the GitHub link in Brave” or “open the second link”
    opens the link from the message in front. If several fit, they get numbers.
  - “Drag this window to the left”, “drag Safari to the top right”, “drag the window
    around” and “drag it here” hold the title bar with Jarvis’s cursor. “Drag the
    blue card to Done” drags something inside a window; some apps ignore this. Dropping on Trash or
    Send asks first. Your own click, key or scroll stops it.
  - “Scroll down on the right side”, “scroll the sidebar” and “scroll here” (the part
    under your pointer) choose the part of the window. A plain “scroll down” moves the
    main part, never the sidebar. “Scroll more” stays in the part you named.
  - Files that Finder shows: “open the first image I can see”, “open the video under
    Movies”, “highlight the only file in the images section”, “open the jpg”. Jarvis
    counts what is visible in that window and does not search the whole Mac. It asks
    before opening a script or app.
  - Jarvis’s cursor: “move the cursor to the top right”, “to the center of the right
    side”, “to the bottom left of the window”, “a little up”, “move the cursor left by
    200 pixels”, then “click” or “scroll here”. It waits there for a minute. Move your
    own mouse and “click” means your pointer again.
  - Open apps by name: “close the Preview app”, “scroll the Preview app”.
  - In a file picker, Finder or another list: “select the logo file”, “select the first
    three images”, “also select notes.txt”, “unselect the second file”. Then “click Open”.
  - “Open Spotlight”, “scroll down in Spotlight” and “close Spotlight” work too.
  - “Show me all the running apps” opens Mission Control. “List the running apps”
    writes them out.
  - “Go to D Drive” finds a folder with a similar name, such as “D-drive”, in your
    home folder or on a connected disk.
  - Opening an app and scrolling start before you finish speaking. Everything else
    waits for the whole sentence.
  - A check mark means Jarvis saw the result. “Sent, not checked” means the command
    was accepted, but Jarvis had no way to confirm it.
- **Tell me when…**: “the download is done”, “this build fails”, “this page
  changes”, “I see Ready” or “Loading disappears”. Jarvis reads the window that was
  in front and tells you once. “What are you watching?” lists them and “stop
  watching” ends them. It watches up to five things for two hours, never in
  terminal apps or windows with password fields. Nothing it reads leaves the Mac.
- **Save that as…**: after a request works, say “save that as morning setup”, or
  “save the last 3 steps as focus”. “Watch what I do” records your requests until you
  save them; “stop recording” drops them. It records requests to Jarvis, not your own
  clicks. A step such as “open that” is refused, since it depends on the screen.
- **App notes**: “in Mail, always sign with Best” or “remember for WhatsApp: keep
  replies short”. Up to five notes per app, also in Settings → General → Assistant
  behavior → App notes. The assistant gets a note only when that app is in front or named.
  “Forget my notes for Mail” removes them. Never store passwords there.
- **Live control** (off by default; Settings → General → Assistant behavior → Voice, or
  “turn on Live control”): “click Continue”, “click that” for whatever is under
  your pointer, “point to Search”. Jarvis draws its own cursor, never moves
  yours, and stops as soon as you click, scroll or type.
- Web: search and open URLs.
- Chained commands: "open spotify, open whatsapp and also open youtube, in spotify play a song" — split and executed in order.
- **Routines**: reusable multi-action workflows, persisted.
- **SafetyGuard**: blocks sudo, destructive operations, protected paths, and installs before anything runs.

**The rest**
- **First-run guide and Setup**: the guide walks a new user through the microphone, permissions, a speech model and an optional AI assistant. **Settings → Setup** shows the same items afterwards, with Spotify under **Extras**.
- **Recording duration**: Voice & speech → Dictation → *Maximum recording time* accepts 1–60 minutes (default 5). It applies to the next ⌘⇧D or ⌘⇧A recording; the floating panel shows elapsed audio time and the active limit. Capture stops and transcribes automatically at that limit, preserving the beginning and end. The bundled English punctuation model can format long prose.
- **On-demand local helper (default: Automatic)**: the bundled native helper shares the command model with developer tools on this Mac. Jarvis itself does not need it. It idles out after 2 minutes. Learned intent inference runs inside Jarvis without starting a helper. Settings → General → History & services → Local helper → *When to run* offers Automatic / Always running / Off; Off also disables learned parsing. Python is used only by development/training tools. See [native runtime migration and benchmarks](native-runtime-migration.md).
- **Insights**: local stats on dictation, commands and success rates.
- **History**: usage totals and spoken requests are kept in one SQLite file, `~/Library/Application Support/Jarvis/jarvis.sqlite`. Turn off **Settings → General → History & services → Save what Jarvis hears** to stop saving spoken requests in the history and the logs. What was saved before stays. No database server is needed.
- **Connections**: Spotify (native macOS controls).
- **rail + panes shell**: Setup, Assistant, Voice, Routines, Connections, Insights, System, About.
- **Start at login**: Settings → General → Open Jarvis at login — macOS opens Jarvis for you when you log in (Login Items via `SMAppService`; no helper app).
- **Memory guard**: if the app's footprint ever exceeds the limit (Settings → General → Advanced → Command safeguards → Memory limit, default ~¼ of RAM), it writes the reason to `~/Library/Application Support/Jarvis/logs/memory.log` and terminates itself instead of dragging your Mac into swap.
- **Rust core (in progress)**: command understanding can route through the Rust pipeline (toggle in About), with shadow-parity logging. Safety, priority and instant information patterns share one Rust policy in both modes. Model HTTP requests use the same cancellable Swift client in both modes.

---

## Local file search and System Settings

Jarvis also searches local files through `NSMetadataQuery` (Spotlight’s index),
and shows the results in Finder. For name/type searches in chosen folders it also
checks their immediate files directly, so a large SDK tree or missing index
entry does not hide a file sitting in Downloads. Try:

- “Open Bluetooth settings” (also Wi-Fi, sound, displays, keyboard, privacy,
  accessibility, microphone, storage, updates, and other supported panes).
- “Find the SLA stage 2 document” or “find the research folder.”
- “Find PDFs from last week in Downloads or Documents.”
- “Find presentations bigger than 20 MB inside D drive.”
- “Find the file that mentions elliptic curves.”
- With results visible: **⌘⇧A**, say **“open the second one”**, then **⌘⇧A**
  again. “Preview it”, “preview the third result”, and “reveal the first one”
  use the same list.

Results show numbered filenames, locations, sizes, and modification dates.
Select a row and press **Space** for Quick Look or **Return** to open it;
double-click also opens it. The list has a fixed order until the next search.
Closing it invalidates voice selection, and selections expire after 10 minutes.
Searches can be cancelled; requests stop gathering after eight seconds and
report partial results honestly. At most 100 numbered results are shown.
Files directly in the requested folders take precedence over nested matches;
exact filename matches rank first. Office lock files (`~$…`) are omitted.
Successful Open closes the results session; Preview keeps it available.

Dates mean **last modified**; “last week” uses the previous calendar week.
Type filters include PDF, legacy/current PowerPoint, Keynote, Word, spreadsheets,
images, audio, video, folders, and indexed mail/text notes. Add custom folders
or drives and their spoken aliases under **Settings → General → File search**. Standard
home folders and unambiguous home-folder/volume names resolve automatically;
unknown or ambiguous names require choosing a location instead of guessing.
Simple singular/plural names such as “PDF” and “PDFs” resolve to the same saved
location when unambiguous. Spoken “Module one” can match “Module 1”.

Search works without the learned model, in either routing mode.
Document content search sees only text that macOS indexes and permits access to;
Spotlight exclusions, disconnected drives, unindexed content, and private
Mail/Apple Notes stores can prevent matches. It does not crawl those databases
or send document contents to an LLM. See [Apple’s indexing overview](https://support.apple.com/102321).

For an owner-local end-to-end audit, set `JARVIS_FILE_SEARCH_AUDIT_MANIFEST` to
an external JSON manifest and run `swift test --filter FileSearchLiveAuditTests`.
The test enables Rust routing and uses the real planner, executor and search.
The manifest contains `locations` (id/name/path), `cases` (command, requiredPaths,
optional exactPaths, success, optional followup), and `actualOpenPaths` (an explicit
allowlist; all other opens are simulated). Results are written beside the manifest.
Keep private manifests/reports outside the repository. Normal CI skips this audit.

## The intent model, and the loop that keeps training it

With assistant mode off, **Cue**, a small model built into the app (about 1.5 MB), reads what
the exact rules do not cover. It needs no download and answers in well under a
millisecond. How it is trained: `training/compact/README.md`. With assistant mode on,
the even smaller **Scout** spots plain commands in live speech, so they need not wait for
the assistant: `training/route/README.md`.

The rest of this chapter is about the earlier, larger model. It is still available:
start Jarvis with `JARVIS_INTENT_MODEL=t5`. It is a **t5-small with ~60M parameters**
(0.06B — small on purpose: it must run locally in milliseconds). It is exported
as int8 ONNX (~196 MB) and run locally through Rust and ONNX Runtime. The local
helper also exposes `/parse_intent` for compatibility; the app normally uses
in-process inference.
The app handles unambiguous single commands locally first, then asks the model
to resolve ambiguous or compound commands.

Public releases are available on Hugging Face: [model and trainable checkpoint](https://huggingface.co/chitesh12545/jarvis-intent-t5-small)
and [screened datasets](https://huggingface.co/datasets/chitesh12545/jarvis-intent-dataset),
under Apache License 2.0. New versions use tags in the same repositories.
The full-precision checkpoint supports further fine-tuning; the app downloads
only the smaller ONNX runtime files and license notices.

In **Setup → Cue, the command model**, use the refresh icon or **Check for updates**,
then **Update intent model** (shown only with the T5 model). Downloads need no Hugging Face account. With no
installed or bundled model, Jarvis starts the approximately 206 MB download on
first launch. Each release is pinned to a commit and verified by SHA-256 before
activation; a failed update preserves the working model. Managed releases live
in `~/Library/Application Support/Jarvis/models/intent` and survive app updates.
The local helper reloads an accepted release when it next handles an intent.
Offline use keeps the installed or bundled model. This model is optional for
dictation and native commands and is separate from the speech models.
Existing app installations need one rebuild to gain these update controls;
subsequent compatible intent releases can be installed from Setup.

It does not stay frozen. Every routing decision the app makes is appended to:

```
~/Library/Application Support/Jarvis/logs/intent_router.jsonl
```

That log supplies candidate training labels. `training/post_train.py` harvests
only complete, explicitly successful runs with successful steps and the matching
final plan. Failed, cancelled, and incomplete runs are excluded. Execution
success is a proxy, not human confirmation of the interpretation; retain
independent evaluations and human corrections.

```zsh
cd training
python prepare_data.py                      # include ALL current shards, validate, deduplicate, split
python post_train.py --harvest              # log → reward-scored training pairs
python post_train.py --train --epochs 3 --init-from out/post --output-dir out/native-search
python post_train.py --eval                 # score a checkpoint
./run_post_train.sh                         # MPS run with CPU fallback (logs to post_train.log)
python export_onnx.py --model out/native-search --dest out/native-search-onnx # stage int8 export for evaluation
python evaluate_native_search.py --candidate out/native-search-onnx
```

For a run limited to new shards, prepare a separate directory and explicitly
exclude harvested execution pairs:

```zsh
python training/prepare_data.py --shards dataset/train-070-spotify-shuffle.jsonl dataset/train-071-system-volume.jsonl dataset/train-072-workspace.jsonl --output-dir training/out/new-shards-data
python training/post_train.py --train --data-dir training/out/new-shards-data --no-rl-pairs --init-from training/out/native-search-final --output-dir training/out/new-shards-candidate --epochs 3 --lr 0.0001 --batch 4 --accum 4 --device cpu
```

This uses only the selected shards for gradient updates. Older commands remain
in the checkpoint's existing weights. Independent evaluation phrases remain
excluded from training. Evaluate a candidate before activating or publishing it.

- The model **never grows** — same t5-small, same vocab. The loop sharpens it.
- Shards 063–065 cover browser targeting and localhost. Shards 066–069 add
  250 native search, Settings, and result-selection examples. Preparation
  includes all shards, excludes conflicting utterances, and keeps identical
  utterances out of both training and evaluation. Checkpoint/export metadata
  records source-shard SHA-256 hashes so later runs can establish coverage.
- For native commands the model classifies the command family; Swift extracts
  exact filenames, scopes, dates, sizes, and result numbers from the original
  utterance. The dataset keeps separate `resolved_args` oracles for end-to-end
  tests. This avoids delegating exact file choice and size arithmetic to a
  generative model.
- `training/eval_native_search.jsonl` is an independent evaluation set and is
  never included in training. Evaluate staged exports before replacing the
  model in `backend/models/intent-t5-small` and rebuilding the app.
- The “RL” script performs continued supervised training on reward-filtered
  execution pairs. New native search/selection labels must also match an
  authored correction; successful file opening alone is not proof of intent.
- Reward: +0.5 valid JSON plan of known intents, +0.4 matches the recorded gold
  plan, +0.1 arg-level exactness. `model_miss` cases are the
  training signal for the next round.
- Misses identify candidates for authored corrections. Failed execution is
  never automatically relabeled as a successful training example.
- Latest accepted int8 export: **16/16** native-command evaluation phrases
  correct, and **125/135** unchanged general-command evaluation phrases
  correct (previous export: **123/135**). Swift separately verifies all
  **266** authored native examples and their exact resolved fields. Model
  metadata records all 69 source shards and the training/evaluation provenance.

Jarvis has no general language model of its own. With assistant mode on, anything the
rules do not cover goes to your assistant. With it off, the intent model tries, and
Jarvis otherwise suggests turning assistant mode on.

---

Command-name corrections and local speech log fields are documented in
[Speech diagnostics](speech-diagnostics.md).

## Try the dictation formatting (the read-aloud test)

Focus an editable text field, press **⌘⇧D**, read a line, then press **⌘⇧D**
again to finish. The pill closes after Jarvis confirms the paste. Repeat with
no editable field focused to test the copy card.

> **um so, basically, we should, you know, move the the standup to ten am**
>
> **push the release friday, no wait monday**
>
> **i, actually, like the slower version and the new theme is twenty five percent faster**
>
> **also meet thursday no wait friday to review it**
>
> **first draft the email second book the room third send the invites**

What good looks like:

| You said | You should get |
|:---|:---|
| um so, basically, we should, you know, move the the standup to ten am | `So we should move the standup to 10am.` |
| push the release friday, no wait monday | `Push the release Monday.` |
| i, actually, like the slower version and the new theme is twenty five percent faster | `I like the slower version and the new theme is 25% faster.` |
| also meet thursday no wait friday to review it | `Also meet Friday to review it.` |
| first draft the email second book the room third send the invites | A numbered list of the three items |

(These exact examples are locked as unit tests — `TranscriptFormatterTests` —
so the docs cannot drift from the behavior.)

Notes:
- The card offers **Copy** (what lands), **Original** (raw text, settings-toggled), **Undo** after a paste, and **Close** — and it auto-closes after **10 s** in every path, so it can never linger on screen.
- Dictation settings live in **Voice & speech → Dictation**: *Auto-paste at cursor* (default on) and *Copy original* (default on). The same pane shows the **last dictation pair** — original + polished — kept across app restarts; only the latest is ever stored.
- Line 2 needs a small **pause after "Friday"** — that is the comma the
  correction rules key on. Without it, only a day or month is replaced (line 4);
  anything else stays as you said it.
- A list needs three items numbered aloud (“first… second… third…”), or two with
  “point one… point two…” or “bullet… bullet…”.
- "like" is the formatter's hard case: it survives as a verb (`I like it.`) and
  as a noun, and is only dropped when comma-delimited ("so, like, go") — never
  when it carries meaning.
- Short checks: `i like it` → `I like it.` · `um open chrome please` →
  `Open Chrome please.` (Chrome is a known proper noun) · `the the dog` →
  `The dog.`
- The punctuation model can only add marks and capital letters. Jarvis checks every
  word against what you said and otherwise keeps the rules text.

For command types instead of dictation, press **⌘⇧A** and say things like
"how many files are in my downloads folder", "open spotify and play a song",
or say "Jarvis, open chrome" hands-free.

---

## 🛠️ Installation & Setup

### New here: one command

After cloning, run this in the project folder:

```zsh
./scripts/setup.zsh
```

It lists everything that is missing, asks before installing anything, then builds
and opens Jarvis. `./scripts/setup.zsh --check` only checks. Steps 1 to 3 below
are for doing it by hand.

### First run: the guide

A new installation opens a short guide: microphone, permissions, the speech
model, an optional AI assistant, and a few phrases to try. Only the microphone and
the speech model are needed. You can skip it, quit midway, and open it again in
**Settings → Setup**. If Jarvis was used on this Mac before, it stays closed.

- **Speech model** — Parakeet v2 (English, 464 MB). A download can be paused and resumed, and is checked before use.
- **AI assistant** — sign in through the program itself, then choose **Check again**.
- **Advanced** in Settings → Setup holds the local helper and Spotify.

### 1) Prerequisites (macOS)

macOS **26.0+**, with Xcode and a matching macOS SDK installed. Swift, Rust,
and the native speech dependencies all use a 26.0 deployment target.

```zsh
/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
brew install cmake ffmpeg portaudio rust
```

### 2) Local models

Live commands use Apple’s on-device `SpeechAnalyzer`/`DictationTranscriber`; macOS installs the selected language when listening starts. Voice & Speech → Recognition selects the live language. Both shortcuts use Parakeet v2. Partial downloads survive restarts and are used only after their size and SHA-256 checksum match.

### 3) Native runtime and development tools

The packaged app includes its native inference libraries.
Python is not required at runtime. Packaging provisions Python 3.11+ export and
test tools under `.build/native-tools/venv`, outside the app, then tests the
native helper before staging its libraries. Training/export scripts remain
Python. The command model lives in `backend/models`; [training](../dataset/README.md) uses the same files.

---

## 🖥️ Launching Jarvis

Build + package + launch (this is the path that has the mic usage descriptions
and the backend bundled — prefer it):

```zsh
./scripts/package_jarvis_app.zsh     # builds Rust cores + app, bundles backend, signs, opens
```

After frontend changes, refresh an existing bundle without reinstalling backend dependencies or importing settings:

```zsh
./scripts/package_jarvis_app.zsh --refresh-app --install
```

`--install` quits the running app, updates `/Applications/Jarvis.app`, verifies its binary ID/signature, and opens that copy. Omit it to refresh only `.build/Jarvis.app`. `swift build` alone updates the development executable, leaving both app bundles unchanged. About shows the source revision and binary ID so you can verify which build is running.

Refreshing an app updates the Swift and Rust binaries without reinstalling backend dependencies.

Crash diagnostics are enabled automatically. **About → Diagnostics** opens `~/Library/Application Support/Jarvis/logs/diagnostics` or copies a summary with the running binary ID and latest crash signature. Each session keeps `session.json`, durable `events.jsonl`, and `runtime.log` (Swift/Objective-C/Rust process output). On relaunch, Jarvis detects an unclean previous exit and copies available macOS `.ips` reports into `crashes/`; delayed reports are collected on subsequent checks. A forced kill can leave an unclean session without an Apple report. Recent sessions and reports are retained locally; runtime output rotates at 8 MB. Logs can include dictated text and commands, so review them before sharing.

During development:

```zsh
./scripts/build_stt.sh --release     # after Rust stt-core changes
./scripts/build_rust_core.sh --release
swift build --build-system native   # development executable; package for permissions
```

### Sharing the app with a friend (no Apple Developer account)

The packaged bundle is self-contained (app, speech runtime and
intent model) and signed with your development certificate — it is **not**
notarized, which costs $99/year. That only affects the *first launch*: macOS
quarantines the zip and shows "unidentified developer". The friend does this
once:

```zsh
# you
ditto -c -k --sequesterRsrc --keepParent /Applications/Jarvis.app ~/Desktop/Jarvis.zip

# your friend (after moving Jarvis.app to /Applications)
xattr -dr com.apple.quarantine /Applications/Jarvis.app
```

(Or: right-click the app → **Open** → **Open** again.)

On their first launch, Jarvis opens on **Setup**, which handles the rest:
microphone + Accessibility grants, a speech model download and
Spotify. Dictation works once the mic and
selected speech model are ready.

Their data (settings, history, logs, models) lives in **their**
`~/Library/Application Support/Jarvis` — nothing personal is inside the bundle.

### Updating Jarvis (delete the old app, unzip the new one)

Updates are safe by design: **nothing that matters lives inside the app
bundle.** Replace the app and the friend's setup carries over:

| What | Where it lives | Survives an update |
|:---|:---|:---|
| Usage totals and history | `~/Library/Application Support/Jarvis/jarvis.sqlite` | Yes |
| Speech models | `~/Library/Application Support/Jarvis/speech-models`, or inside the app when bundled | Yes |
| Settings (toggles, backend mode, follow-up window, setup state) | `~/Library/Preferences/local.jarvis.macos.plist` | Yes (same bundle id) |
| Microphone + Accessibility grants | macOS TCC, keyed to the signing identity | Yes — **sign every build with the same certificate**; an ad-hoc or different-cert build breaks the grants |
| Downloaded intent model | `~/Library/Application Support/Jarvis/models/intent` | Yes; update independently in Setup |
| Bundled intent fallback, STT core, app code | Inside the bundle | Replaced by the new build |

The steps:

```zsh
# you: build, sign, zip
./scripts/package_jarvis_app.zsh
ditto -c -k --sequesterRsrc --keepParent /Applications/Jarvis.app ~/Desktop/Jarvis.zip

# friend: quit first (quitting also stops the Python helper), then swap
#   ⌘Q in Jarvis → drag the new Jarvis.app over the old one in /Applications
#   right-click → Open once (quarantine applies to every fresh download)
```

Do **not** delete `~/Library/Application Support/Jarvis` — that is where the
friend's configuration, logs and stats live. If the backend ever
reports a stale helper, quitting Jarvis also stops it; the new version starts
its own.

After an update the Setup pane still shows every optional item as configured.

### Start at login

Toggle **Settings → General → Open Jarvis at login** and macOS opens Jarvis for you when you log in. Enable it from the packaged app (`./scripts/package_jarvis_app.zsh`) — a bare `swift run` binary has no bundle identity to register. If macOS wants approval first, the same card shows an **Open Settings** row that lands in System Settings → General → Login Items.

### Permissions — read this once

- **Microphone** is required for everything voice-related. Grant it and restart.
- **Accessibility** is what lets Jarvis paste dictated text into other apps
  (`Privacy & Security → Accessibility → Jarvis`).

The Accessibility grant is matched to the app's **signature**. The packaging
script signs with your Apple Development identity when one exists — then the
grant survives rebuilds. If the app was ever signed ad-hoc (or you switch
machines), the toggle can show ON while the grant actually belongs to an older
build: if dictation reports "Auto-paste blocked" or pastes nothing, remove
Jarvis from that list with **−** and re-add it — once. The app logs
`[AX] Auto-paste permission: …` at every mic start so this is never a mystery.

---

## 🎙️ Command syntax

New here? **[practice.md](../practice.md)** is the hands-on tutorial — every capability with exact phrasings. The short version:

```text
# Apps
Jarvis open brave browser
Jarvis close spotify

# Files
Jarvis create file test.txt
Jarvis create folder demo
Jarvis how many files are in my downloads folder
Jarvis what is the latest ppt I have
Jarvis open the most recent pdf in downloads

# Media / system
Jarvis play lofi beats on spotify
Jarvis set the volume to forty percent
Jarvis dim the screen

# T3 Code (no "T3 Code" needed while it is in front)
Jarvis open the running thread in the project garden
Jarvis open the thread about the login page
Jarvis open the second thread in the garden project
Jarvis new thread in the project garden
Jarvis what threads are running
Jarvis tell the login thread to add a test      (asks before sending)
Jarvis stop the login thread
Jarvis show the diff in T3 code

# Questions
Jarvis explain quantum computing
```

---

## 📂 Local backend endpoints (`http://127.0.0.1:8000`)

Requests require `X-Jarvis-Token`, read from the private
`~/Library/Application Support/Jarvis/backend_auth.token` file (or `JARVIS_DATA_DIR`).
The token rotates at each backend startup; app clients read it automatically.
Run one backend worker. All routes require the header; legacy Spotify routes and
unauthenticated OAuth callback exceptions have been removed.
This protects API access from other OS users and unauthenticated browser requests;
it does not isolate the app from processes that can read files as the same user.

| Endpoint | Method | Description |
|:---|:---:|:---|
| `/health` | `GET` | Backend health check |
| `/parse_intent` | `POST` | Learned intent router (t5-small int8 ONNX) → JSON plan |

---

## 🔒 Security & privacy

- Speech, punctuation and the intent router all run **locally**. Spotify’s desktop app handles its own network connection.
- **SafetyGuard** screens every plan pre-execution and each action: sudo and
  destructive operations, protected paths (system dirs), and install commands
  are blocked or previewed, never run.
- Usage totals and spoken requests are stored in a SQLite file on this Mac, readable
  only by your user account. The history switch stops saving spoken requests in the history and the logs. Nothing
  is sent anywhere.
- Settings and history live in `~/Library/Application Support/Jarvis` (or
  `JARVIS_DATA_DIR`). Runtime updates never modify the signed app bundle.
- Usage is buffered in a file until SQLite has saved it, and each batch has its own ID,
  so an outage or a retry does not lose or double-count usage. Local events are
  batched for up to one second and persisted immediately on shutdown.

## Development checks

```zsh
swift test                              # real system actions are opt-in
cargo test --locked --manifest-path rust-core/Cargo.toml
zsh scripts/test_stt.zsh                 # no microphone/model required
python3 -m venv /tmp/jarvis-tests
/tmp/jarvis-tests/bin/pip install numpy
/tmp/jarvis-tests/bin/python -B -m unittest discover -s training -v
```

`JARVIS_RUN_SYSTEM_TESTS=1 swift test --filter SystemPipelineE2ETests` runs the
separate harness that opens/closes real apps and controls Spotify. See
[docs/architecture.md](architecture.md) for policy ownership and lifecycle rules.

### Continuous integration

[GitHub Actions](../.github/workflows/tests.yml) builds both native bridges and runs
Swift, Rust and Python regression tests on macOS 26.
Live microphone and hardware-control checks remain opt-in.


### Pipeline diagnostics and reviewed corrections

Correlated timing/status events are written to `logs/pipeline.jsonl` under the
Jarvis data directory, with one rotated predecessor (about 4 MB total). These
new events omit transcript text by default; older opt-in dictation diagnostics
and existing command logs have their own content policies. Set
`jarvis.diagnostics.includeText` only for intentional local debugging.
Settings → General → Advanced → Command safeguards → Correct a command saves human-reviewed corrections locally without
starting training or automatically adding them to a dataset.

`python3 scripts/evaluate_pipeline.py RECORDS.jsonl --output REPORT.json`
reports speech word errors, exact plans, verified effects and latency separately.
`python3 training/calibrate_intent.py DEVELOPMENT_REPORT.json --output CURVES.json`
inspects confidence risk/coverage without modifying serving thresholds or models.
See [the architecture](architecture.md).
