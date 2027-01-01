# What Jarvis does itself, and what goes to the assistant

In Assistant mode every request goes one of three ways. The exact rules look first. **Scout** decides what they leave open.

| Way | When | Example |
|---|---|---|
| Direct | Jarvis knows every step | "open a new tab and go to YouTube" |
| Both | The first steps are known, the rest needs eyes or thought | "open YouTube **and find a good sewing video**" |
| Assistant | It needs reading, judging or writing, or hangs on a condition | "which of these is cheaper?" |

Direct steps start at once and use none of your subscription. With "both", the known steps run while the assistant is still
starting. It is then told what was done and gets only the rest.

## Direct

| Area | What you can ask for |
|---|---|
| Apps | open, switch to, hide, quit, force quit, quit all, list what is running |
| Tabs | new, close, reopen, next, previous, by number or name, close the others, list |
| Pages | back, forward, reload, zoom, scroll by steps, to the top or bottom, or continuously |
| Websites and search | open a known site; search Google, YouTube, Amazon, Wikipedia, GitHub, Reddit, Bing, DuckDuckGo or Maps |
| Windows | halves, quarters, centre, full screen, minimise, restore, next display, Mission Control, show the desktop |
| Sound and picture | volume, mute, brightness, contrast, dark mode |
| Music and video | play, pause, next, previous, seek, speed, captions, skip an ad, a song, a playlist, shuffle |
| Mac | settings pages, Wi-Fi, Bluetooth, Focus, lock, sleep, restart, screenshots, screen recording, battery, storage, memory, IP address |
| Files | find, open, count, newest or biggest, select, rename, create, file windows |
| Text | copy, cut, paste, undo, redo, select all, save, print, type what you say, prompt mode |
| On the screen | click or point at something by its name or number, press keys, fill in form fields |
| Chats | open a chat, search chats, play or pause a voice message |
| T3 Code | threads, models and providers, search, stop, snooze, pin, commit and push |
| Small things | timers, sums, notes, routines, clear drawings |

Questions before deleting, sending, paying or shutting down stay as they are.

## What may run ahead of the assistant

Only steps that are quick, can be seen and can be taken back: opening and closing apps, sites, folders and settings, searches
you named, tabs, page and window moves, zoom, volume, brightness and play or pause. Typing, sending, deleting, files and
anything after "if", "when", "unless", "don't" or "instead" never runs ahead.

## How good it is

120 made-up requests were written after the last change and used once, on 1 January 2027.

| Requests meant for | Before | Now |
|---|---|---|
| Jarvis alone (50) | 44 | 50 |
| Both (30) | 0 | 27, and 2 more were done without the assistant |
| The assistant (40) | 35 | 36 |

Of the four that did not reach the assistant, two asked to point at something, which Jarvis first tries itself. The other two
("find out who wrote this" as a file search, "close reading of this poem" as closing an app) were fixed afterwards.

The test sentences are in `training/route/ways_test*.jsonl`. `JARVIS_ROUTE_MODEL=0` turns Scout off. Training is described in
[training/route](../training/route/README.md).
