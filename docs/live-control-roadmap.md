# Live control roadmap

Goal: Jarvis understands a spoken request and does it on the Mac, using the
fastest route that is certain, with a cursor of its own.

## How a request is handled

1. Fixed phrases run directly, without a model.
2. A small local model maps unusual wording to one known action.
3. Requests with several steps or judgement go to the user's own subscription.
4. A local vision model finds a target only when the app does not describe it.

Every route ends in the same actions, checks and confirmations.

## Phases

| Phase | Contents | State |
| --- | --- | --- |
| 1. Direct commands | Files through Finder, windows, keys, scrolling, system, video, chats, confirmations | Built; WhatsApp not yet tried on a real account |
| 1b. App commands | Reminders, calendar, notes, tabs, maps, mail drafts, slides | Built; not yet tried live |
| 2. Live control | Own cursor, click and point by name, stops when the user steps in | First version built |
| 2b. Quick control | Links, numbers on every control, dragging, early start, watching, saved requests, app notes, checked results | Built |
| 3. Assistants | Streamed steps that run while the next is written, drawing on screen, status at the top of the screen | Built; tried with Claude Code on a test page, not yet with Codex |
| 4. Small local model | [Benchmark](small-brain.md) done; too many wrong actions to switch on, so fine-tuning is next | Tested |
| 5. Vision | Small screen model for apps without accessibility information | Planned |
| 6. More subscriptions | Claude Code, Antigravity, OpenCode, with a model and reasoning level for each | Built; Claude Code and Antigravity answer, OpenCode needs a signed-in provider |

## Rules for every phase

- Sending, paying and deleting ask first. Passwords are always typed by the user.
- The user's pointer is never moved. Any input from them stops Jarvis.
- Nothing ambiguous is guessed; Jarvis lists or highlights the choices.
- Users sign in to their own subscriptions. Jarvis never reads their credentials.
