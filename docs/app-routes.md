# Direct app control on macOS 27

This inventory describes possible voice commands. It does not imply Jarvis implements them all.

## Evidence and permissions

- **Local** means the installed bundle advertised a route via `sdef`, scripting resources, `Info.plist`, `Metadata.appintents/extract.actionsdata`, an extension or an installed executable. No command was tried against a live account. Schemes are representative. Registration alone proves no particular URL format.
- **Inspection caution** — `sdef` can start applications while retrieving legacy dictionaries. For a strictly offline inventory, inspect bundled `.sdef`, `.scriptSuite` and `.scriptTerminology` files directly.
- **Linked** syntax comes from vendor documentation. **Candidate** means the on-screen behavior still needs testing. A missing dictionary or action file doesn't rule out other integrations.
- **AS** requires macOS Automation permission for that target. **AX** requires Accessibility for the controlling process. Use [AXUIElement](https://developer.apple.com/documentation/applicationservices/axuielement) only on verified controls. **URL**, **CLI** and **API** normally need neither grant. File access, app sign-in, services and other requirements are listed where relevant.
- **Intent** identifies bundled actions. Check availability in Shortcuts before offering one. A configured workflow may request its own permissions. [Apple's CLI](https://support.apple.com/guide/shortcuts-mac/run-shortcuts-from-the-command-line-apd455c82f02/mac) runs it with `shortcuts run <workflow>`. Local `shortcuts help list` confirms `shortcuts list` enumerates personal workflows. The library was left unread.
- **+** writes or changes state on explicit request. **!** ask for confirmation with the exact target before acting. Always confirm sends, public shares, invitations, calls, payments, deletions, overwrites and running untrusted code. Unmarked examples are navigation, queries or reversible playback. Percent-encode URL parameters and pass CLI arguments separately.

## Everyday apps

| App | Local routes and useful spoken requests |
|---|---|
| Mail | AS “Check mail” → `check for new mail`. “Draft a reply” → `reply … with opening window` +. “Send the draft” → `send` !. URL `mailto:` for compose. Intent `SearchMailIntent` and `SaveDraftIntent`. Mail account required. |
| Calendar | AS “Show Friday” → `view calendar at` date. “Show this week” → `switch view to week view`. “Block an hour” → `make new event` with start/end +, invitations !. URL `webcal:` for subscriptions +. |
| Notes | AS “Find a note by title” → filter `notes` by `name`, then `show`. “Create a note” → `make new note` +. Intent “Add to this note” → `AppendToNoteLinkAction` +. URL `notes:`. Locked notes need unlocking. |
| Reminders | AS “Remind me at five” → `make new reminder` with `remind me date` +. “Show overdue tasks” → filter `due date` and `completed`. “Show my list” → `show list`. Intent `TTROpenSmartListAppIntent`. |
| Messages | AS “Find a group chat” → match `name` of `chats`. “Send to this chat” → `send … to` resolved chat !. URL “Start a draft by number” → [`sms:<number>`](https://developer.apple.com/library/archive/featuredarticles/iPhoneURLScheme_Reference/SMSLinks/SMSLinks.html), candidate on Mac. AS has no open-chat verb. |
| WhatsApp | URL `whatsapp:`. [Click to chat](https://faq.whatsapp.com/5913398998672934) uses `https://wa.me/<international-digits>`. Siri extension declares `INSearchForMessagesIntent` and `INSendMessageIntent` !. AX candidates “Search chats” → focus `ChatListView_SearchBar_TextField` and set AXValue. “Open a chat by name” → AXPress one matching chat/contact result, verify `NavigationBar_ConversationHeader`. Identifiers found in binary only. Opening can mark messages read. |
| Music | AS “Find tracks” → `search library playlist 1 for` text. “Play a playlist” → `play playlist`. “Skip” → `next track`. URL `music:`. Streaming needs an account. |
| Spotify | AS “Pause” → `pause`. “Go to two minutes” → set `player position` to 120. “Play this album” → `play track` with a known Spotify URI. URL `spotify:`. Requires sign-in. |
| Photos | AS “Find sunsets” → `search for` text. “Show that photo” → `spotlight` a unique media item. “Export selection” → `export selection to` folder +. URL `photos:`. Requires library and destination access. |
| Maps | URL `maps:`. [Map links](https://developer.apple.com/documentation/mapkit/unified-map-urls) “Find coffee” → `https://maps.apple.com/search?query=coffee`. “Directions to a place” → `/directions?destination=…`. Intent `MapsShowPlacesInAppIntent`. Current position needs Location Services. |
| Safari | AS “Switch to that tab” → match `name` or `URL`, set `current tab`. “Save this page” → `add reading list item` +. “Show bookmarks” → `show bookmarks`. URL `https:`. |
| Google Chrome and Brave Browser | Each has AS “Find a tab” → match `title` or `URL`, set `active tab index` and bring its window forward. “Refresh” → `reload active tab`. “Go back” → `go back`. Target each app explicitly for `https:`. No page JavaScript needed. |
| VLC | Local legacy `vlc.scriptSuite` and `vlc.scriptTerminology` verified after `sdef` timed out. AS “Pause” → check `playing` before toggling `play`. “Seek to 90 seconds” → set `current time`. “Full screen” → check `fullscreen mode`, toggle `fullscreen`. URL `rtsp:`. |
| Finder | AS “Reveal this file” → `reveal` alias. “Select these files” → `select`. “Make a folder” → `make new folder` +. “Move to Trash” → `delete` !. URL `file:` or `smb:`. Respect protected folders and share credentials. |
| System Settings | AS “Open Displays” or “Show Accessibility” → enumerate `panes`, match one localized name, `reveal` its pane or anchor. URL `x-apple.systempreferences:` registered. Security changes ! may require authentication. |
| Rectangle | URL [`rectangle://execute-action?name=left-half`](https://github.com/rxhanson/Rectangle#url-actions) for “Left half”. “Maximize” → `maximize`. “Next screen” → `next-display`. Rectangle needs AX. Target the front window. |
| BetterDisplay | Intent “Raise brightness” → `IncreaseBrightnessAllDisplaysIntent` +. “Lower brightness” → `LowerBrightnessAllDisplaysIntent` +. “Change HDR” → `HdrIntent` + on supported hardware. URL `BetterDisplay:`. |

## Documents and development

| App | Local routes and useful spoken requests |
|---|---|
| Word | AS “Count words” → count `words` of active document. “Export PDF” → `save as` with `format PDF` +. URL `ms-word:`. |
| Excel | AS “Read this cell” → `value of range` on active sheet. “Find a value” → `find` on range. “Recalculate” → `calculate` +. URL `ms-excel:`. |
| PowerPoint | AS “Present” → `run slide show` on `slide show settings`. “Next slide” → `go to next slide` on slide show view. “End presentation” → `exit slide show`. URL `ms-powerpoint:`. |
| Keynote | AS “Present from slide five” → `start` document `from slide 5`. “Next” → `show next`. “Stop” → `stop`. Intent `KNDocumentBackgroundExportIntent` +. |
| Pages | AS “Start a document” → `make new document` +. “Export PDF” → `export … as PDF` +. Intent `TPNewDocumentIntent` and `TPDocumentBackgroundExportIntent`. |
| Numbers | AS “Read B3” → `value of cell "B3"` in a resolved table. “Insert row” → `add row below` +. “Export CSV” → `export … as CSV` +. Intent `TNDocumentBackgroundExportIntent`. |
| VS Code | URL `vscode:`. [CLI](https://code.visualstudio.com/docs/configure/command-line) “Open project” → `code <folder>`. “Go to line 40” → `code --goto <file>:40`. “Compare files” → `code --diff <a> <b>`. Respect Workspace Trust. |
| Xcode | AS “Build”, “Run tests”, “Stop build” → workspace document `build`, `test`, `stop`. Check returned scheme action result. CLI `xcodebuild` installed. URL `xcode:`. Build and test execute project code +. |
| Docker Desktop | URL `docker-desktop:`. [CLI](https://docs.docker.com/reference/cli/docker/container/) “List running containers” → `docker container ls`. “Show resource usage” → `docker container stats --no-stream`. “Restart container” → `docker container restart <id>` !. Requires access to the selected Docker engine. |
| GitHub Desktop | URLs `x-github-client:` and `github-mac:`. Bundled CLI source supports “Open repository” → [`github open <folder>`](https://docs.github.com/en/desktop/overview/launching-github-desktop-from-the-command-line) and “Clone repository” → `github clone <url>` +. CLI launcher absent from PATH. Private repositories need sign-in. |
| Android Studio | URL `idea:`, project document type and `studio` executable. “Open project” or “Open source file” → `open -a "Android Studio" <path>`. Trust projects before running builds. |
| Antigravity IDE | URL `antigravity-ide:`, bundled `antigravity-ide` CLI. “Open file” or “Open directory” → pass path to launcher, candidate. |
| Blender | “Open scene” → `open -a Blender <scene>`. [CLI](https://docs.blender.org/manual/en/3.5/advanced/command_line/render.html) “Render frame five” → `Blender -b <scene> -o <new-output> -f 5` +. Use trusted scenes. |
| MongoDB Compass | “Open local connection” or “Open cluster” → target Compass with registered `mongodb:` or `mongodb+srv:` URI, candidate. No credentials in URLs. Connection requires server access. |
| PostgreSQL 18 tools | pgAdmin, SQL Shell, Stack Builder and Reload Configuration installed. [CLI](https://www.postgresql.org/docs/current/app-psql.html) “List databases” → `psql -X -l`. “List tables” → `psql -X -c '\dt'`. Use an authorized read-only connection. |
| Python 3.14 | IDLE and Python Launcher declare Python scripts. “Edit script” → `open -a IDLE <file>`. “Run script” → `python3 <file>` !. |
| Ollama | URL `ollama:`, CLI `ollama`. Local API “List models” → [GET /api/tags](https://docs.ollama.com/api/tags). “Which are loaded?” → [GET /api/ps](https://docs.ollama.com/api/ps). Requires running service on loopback port 11434. Neither invokes inference. |

## Other installed apps and useful built-ins

| App | Local routes and useful spoken requests |
|---|---|
| The Unarchiver | AS “Extract here” or “Extract into a folder” → `unarchive` with `to` destination and `creating Folder` +. Keep `deleting Original` false. |
| GarageBand | Project and MIDI document types. “Open project” or “Import MIDI” → `open -a GarageBand <file>` + for imports. Scripting flag present, `sdef` timed out. |
| Claude, ChatGPT and T3 Code (Beta) | URL registrations respectively `claude:`, `codex:`, `t3code:`. For each, “Bring app forward” → `open -a <app>`, “Hide app” → `NSRunningApplication.hide()`. No model invocation or prompt submission. |
| Shortcuts | AS `run`, URL `shortcuts:`, CLI as above. “Run approved workflow” → `shortcuts run`. “View workflow” → `shortcuts view`. Confirm effects of the entire workflow !. |
| Preview | AS “Open PDF” → `open`. Intent “Rotate a page” → `RotatePageIntent` +. “Resize image” → `ResizeIntent` +. |
| QuickTime Player | AS “Play” → `play`. “Pause” → `pause`. “Enter presentation mode” → `present`. Recording ! needs relevant camera, microphone or screen capture access. |
| TextEdit | AS “New text document” → `make new document` +. “Save a copy” → `save … in` new file +. |
| Books | Intent “Open latest book” → `OpenMostRecentBookIntent`. “Pause audiobook” → `PauseCurrentAudiobookIntent`. URL `ibooks:`. |
| Voice Memos | Intent “Find a recording” → `SearchRecordings`. “Play memo” → `PlaybackVoiceMemoIntent`. “Start recording” → `RecordVoiceMemoIntent` ! requires microphone. |

## Next 15 commands by likely utility relative to implementation effort

Prefer common requests with a direct route and an observable result. Effort assumes an existing app launcher and Apple event transport.

1. “Show this week in Calendar” — low, one view command.
2. “Remind me at five” — medium, resolve a local time and verify the reminder.
3. “Find the tab about this topic” — medium, reuse the match across three browsers.
4. “Open this file at line 40” — low, one VS Code argument.
5. “Find my note by title” — low, query and show a single match.
6. “Add this page to Reading List” — low, one Safari command.
7. “Show overdue reminders” — low, two filters.
8. “Give me directions there” — low, encode a resolved destination.
9. “Draft a reply to the selected email” — medium, require one selection and leave the draft open.
10. “Find photos of the beach” — low, search and reveal results.
11. “Show the next slide” — low, dispatch to the active presentation app.
12. “Export this document as PDF” — medium, map formats and avoid overwrites.
13. “Show running containers” — low, format CLI output for speech.
14. “Run this workspace’s tests” — medium, check trust and follow the scheme result.
15. “Compare these files” — low, pass two resolved paths to VS Code.
