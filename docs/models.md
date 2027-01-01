# The models in Jarvis

Everything here runs on this Mac.

| Name | What it does | Size | Kind |
|---|---|---|---|
| **Scout** | Decides for each live request: Jarvis alone, the assistant, or known steps first and the rest to the assistant ([list](scout.md)) | 0.9 MB | Own model, `rust-core/models/route.json`, [training](../training/route/README.md) |
| **Cue** | Turns a request into an action when assistant mode is off | 1.6 MB | Own model, `rust-core/models/compact.json`, [training](../training/compact/README.md) |
| **Glide** | Moves Jarvis's cursor: clicks, drags, drawing and scrolling | – | Own rules, no trained model: `Sources/JarvisMacOS/Control/` |
| **Comma** | Adds punctuation and capital letters to dictation | 7.5 MB | Edge-Punct-Casing, trained further on prompts and conversation, [training](../training/punctuation/README.md). Builds without the retrained file use the original |
| **Parakeet** | Turns speech into text | 464 MB | NVIDIA Parakeet TDT 0.6B v2 |

**Cue Classic** is the earlier 98 MB T5 model. Start Jarvis with `JARVIS_INTENT_MODEL=t5` to use it,
and with `JARVIS_ROUTE_MODEL=0` to go without Scout.

## How well they do

Measured on 31 December 2026 with sentences neither model had seen. Both used the same rules around the model.

| 840 requests | Cue Classic | Cue | Cue with exact commands as a net (in the app) |
|---|---|---|---|
| Right action (of 630) | 416 | 474 | 481 |
| Unusual wording (of 140) | 90 | 86 | 86 |
| Wrong action carried out | 117 | 20 | 26 |

The last column was chosen after looking at these results, so a new test may come out slightly lower.
Cue has since learned to play voice messages. On the same requests it now gets 482 right and 26 wrong.
Scout named the right kind of request in 568 of 600 cases and never took one of the 200 meant for the assistant.
Since 1 January 2027 it also splits requests. Of 120 new ones, 50 of 50 direct, 27 of 30 combined and 36 of 40 assistant
requests went the right way ([details](scout.md)). The retrained Comma finds 90% of the question marks in real prompts
instead of 55%, and 73% of the sentence ends inside them instead of 63% (F1 scores).
