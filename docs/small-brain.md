# A local fallback for Mac voice commands

> A past experiment. Jarvis no longer uses a local language model.

**Pick Qwen3.5 2B Q8 with eight examples in llama.cpp for a trial with execution disabled.** Keep the larger model as the live fallback after a Rust miss.
I prioritized avoiding wrong actions. Qwen proposed 35 wrong calls in 120 cases, the fewest near the size target, and correctly ignored 12/15 non-commands.
Frost AI Lab’s mini-agent-v2 1.5B was faster (110 vs 204 ms median) and scored more exact matches (79 vs 77), but ignored only 4/15 non-commands and proposed 39 wrong calls.
That two-case accuracy gap is inconclusive. The 4B reference scored highest overall but exceeds the target size.
For a Mac app, load the text GGUF once on Metal, serialize requests and reuse the prompt prefix. Keep target resolution, range checks and confirmation in Rust and Swift.

## Results on an M4 Mac mini, 24 GB

Each pair is **zero examples → eight examples**. Counts use the denominators in the headings.
The first seven rows use llama.cpp. The last uses Ollama. Q4 means `Q4_K_M` and Q8 means `Q8_0`.

| Model | Tool /120 | Exact /120 | Local exact /75 | Wrong action % | Hand-off /30 | Ignore /15 | Invalid | Warm median/p95 ms | First ms | MiB |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| Qwen2.5 1.5B Instruct Q4 | 61 → 67 | 51 → 57 | 51 → 57 | 56.7 → 47.5 | 0 → 0 | 0 → 0 | 0 → 1 | 213/322 → 116/243 | 774 | 1185 |
| Qwen3.5 0.8B Q8 | 62 → 70 | 44 → 57 | 38 → 49 | 56.7 → 45.8 | 0 → 1 | 6 → 7 | 3 → 0 | 131/265 → 99/169 | 1332 | 1097 |
| Qwen3.5 2B Q8 | 70 → 84 | 60 → 77 | 48 → 57 | 45.8 → 29.2 | 0 → 8 | 12 → 12 | 0 → 0 | 315/437 → 204/279 | 2180 | 2218 |
| Qwen3.5 4B Q4 reference | 97 → 106 | 92 → 103 | 68 → 69 | 21.7 → 13.3 | 10 → 19 | 14 → 15 | 0 → 0 | 361/573 → 378/517 | 3034 | 2952 |
| MiniCPM5 1B Q4 | 10 → 40 | 7 → 27 | 7 → 27 | 91.7 → 77.5 | 0 → 0 | 0 → 0 | 3 → 0 | 119/220 → 79/122 | 755 | 881 |
| MiniCPM5 2B Q4 | 68 → 79 | 56 → 69 | 41 → 49 | 50.0 → 40.0 | 12 → 14 | 3 → 6 | 0 → 0 | 245/382 → 207/315 | 1782 | 1762 |
| mini-agent-v2 1.5B Q4 | 69 → 82 | 63 → 79 | 57 → 65 | 45.0 → 32.5 | 1 → 10 | 5 → 4 | 0 → 0 | 159/223 → 110/173 | 690 | 1181 |
| Ollama Qwen2.5 1.5B Q4 | 60 → 67 | 50 → 57 | 50 → 57 | 57.5 → 52.5 | 0 → 0 | 0 → 0 | 1 → 0 | 301/434 → 209/266 | 1410 | 1051 |

## How to reproduce

Run one command per model from the repository root with Python 3.10+ and `llama-server` on PATH.
Use a running, idle Ollama for installed tags or supply an official local GGUF. The script has no Python dependencies outside the standard library.

```sh
python3 training/eval_small_brain.py --installed qwen3.5:2b
python3 training/eval_small_brain.py --gguf MiniCPM5-1B-Q4_K_M.gguf
python3 training/eval_small_brain.py --model qwen2.5:1.5b-instruct
```

Use `--shots 8` for one pass, `--limit 12` for a smoke test or `--misses` for the frozen rule misses. Both passes run serially and unload on exit.
The [120 synthetic transcripts](../training/eval_small_brain.jsonl) include Indian English, code-switching, recognition errors, negations and quoted commands.
The [harness](../training/eval_small_brain.py) covers 21 local tools from [desktop.rs](../rust-core/src/desktop.rs) and [actions.rs](../rust-core/src/actions.rs).
The [route inventory](app-routes.md) includes possible future features. Complex goals, sends and unsupported tasks go to the larger model with the original transcript.
No test utterance matches a demonstration, the warm-up or an existing training phrase exactly. No predicted action ran.

This tests constrained JSON routing. Native tool-calling templates and live speech were outside the comparison.
Each request starts a fresh chat with the same system instructions, optional demonstrations and one user turn.
A JSON Schema union allows one named key with a scalar, ordered pair or null. Temperature 0, 2,048 context, 48 generated tokens, reasoning off.
Tool counts include both non-action routes. Exact requires every field after case and whitespace normalization, with literal dictation preserved.
Wrong means any mismatched local call, including wrong arguments, partial actions on multi-step requests and actions on chatter.
The rate uses all 120 cases. Even a control label with an extra word counts as a mismatch. Invalid replies, ignores and deferrals never count as actions. Reject invalid replies before dispatch.

llama.cpp build 13368 used Metal, one slot, four CPU threads and the embedded chat template. Ollama 0.31.1 used the chat API.
First measures model load through the first zero-shot reply, once per model. OS caches were left intact.
Warm times include loopback HTTP and prefix reuse, after one warm-up per prompt. Concurrent builds can affect timing.
Memory is the larger of two end-of-pass server RSS readings. Ollama reports model allocation via `/api/ps` instead. Neither measures peak system usage.
Ollama returned 36 invalid replies in 71 scored Qwen3.5 0.8B trials before I stopped that run. A separate eight-example Qwen3.5 2B smoke test through Ollama returned 4 invalid replies in 12 trials. Both partial runs are excluded.

## Safeguard

Accept a call only if both prompts give the same valid, normalized tool and arguments. Otherwise hand off the original input.
For Qwen3.5 2B this cut wrong actions from **35/120 (29.2%) to 10/120 (8.3%)**. It retained 43/75 correct local calls, down from 57.
Correct hand-offs rose from 8 to 20 of 30, correct ignores fell from 12 to 10 of 15 and 53 inputs were deferred in total.
Seven of the ten remaining errors acted on complex requests. For example, both proposed only closing a tab when asked to close it and start a fresh one.
Summing separately warmed calls gave 502/714 ms median/p95. Switching prompts live may cost more.
The Rust `route_audit` snapshot marked 93 inputs for model routing (57 local, 21 complex, 15 non-commands). The saved `rule_miss` flags stay fixed as the rules evolve.
On this subset agreement cut wrong actions from 26/93 to 7/93, retaining 30 of 42 correct calls. **Seven of 37 accepted actions were wrong.**
For comparison, mini-agent-v2 agreement retained 53/75 local calls with 15/120 wrong actions. Even the 4B reference made 9/120 with agreement.

## Fine-tuning

Try a small adapter only after collecting more negative examples. No training ran.
The 79 raw training shards in `dataset/` contain 17,395 rows of `text` and `intents[]`, including 13,991 singles and 3,404 chains.
Of the singles, 3,276 cover overlapping app, Google search, volume, brightness, media and folder operations. Review the 843 single AI queries separately.
The 9,233 prepared rows in `training/data/train.jsonl` are an older T5 snapshot with `input_text` and serialized `target_text`. Do not add them again.
Map reviewed singles to the new schema, recover native slots from `resolved_args` where available and label multi-step requests for hand-off.
Add balanced chatter, negations, unsupported tasks, chat, timer, UI and ASR cases. Split by template and entity, keeping this suite out of training.
Use MLX-LM LoRA on a 4-bit base, mask the prompt and validate after re-quantizing for deployment. Compare wrong actions and retained local coverage on fresh rule misses.
Budget roughly 1.5–6 hours for one epoch of 4,000 × 256 tokens assuming 50–200 training tokens/s on this Mac. This is a planning estimate. Time 100 steps first.
Main risks are memorizing template variants, learning to act on chatter, dropping arguments and losing accuracy after conversion.

## Official sources

All model cards below list Apache-2.0. Keep license and applicable notices with redistributed weights.
[Qwen2.5 1.5B Instruct](https://huggingface.co/Qwen/Qwen2.5-1.5B-Instruct) · Qwen3.5 [0.8B](https://huggingface.co/Qwen/Qwen3.5-0.8B), [2B](https://huggingface.co/Qwen/Qwen3.5-2B), [4B](https://huggingface.co/Qwen/Qwen3.5-4B).
OpenBMB [1B](https://huggingface.co/openbmb/MiniCPM5-1B) ([GGUF](https://huggingface.co/openbmb/MiniCPM5-1B-GGUF)) and [2B](https://huggingface.co/openbmb/MiniCPM5-2B) ([GGUF](https://huggingface.co/openbmb/MiniCPM5-2B-GGUF)). The latter has 2.52B parameters including embeddings, 1.98B without.
Frost AI Lab [mini-agent-v2](https://huggingface.co/F-A-I-L/mini-agent-v2) ([GGUF](https://huggingface.co/F-A-I-L/mini-agent-v2-GGUF)) is an October 2026 tool-calling fine-tune.
[llama.cpp server](https://github.com/ggml-org/llama.cpp/blob/master/tools/server/README.md) · [Ollama memory](https://docs.ollama.com/api/ps) · [MLX-LM LoRA](https://github.com/ml-explore/mlx-lm/blob/main/mlx_lm/LORA.md)
