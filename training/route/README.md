# Scout, the route model

The model works with assistant mode and final live speech. Set `JARVIS_ROUTE_MODEL=0` at launch to turn it off. Earlier partial commands, typed requests, saved routines and the assistant-off T5 path keep their existing behavior. The build embeds one JSON artifact including the vocabulary and the tokenizer's phrase groups. There is no runtime model download, external library or Python process.

Scout answers two questions. The first, below, is which of 15 kinds a request is. The second is which way it goes: to Jarvis, to the assistant, or to both in turn. See [docs/scout.md](../../docs/scout.md).

## Both ways

`ways.py` makes 32,000 requests (a known step, a task, or a step and then a task, with conditions and questions as counterexamples). `train.py` fits a second set of weights over the same features and stores it in the same file as `way_weights`. The held-out accuracy of 99.6% is on sentences from the same templates and says little. `ways_test_3.jsonl` is the honest measure.

`rust-core/src/route_split.rs` cuts a request at "and", "then" and commas. The longest first part that the exact rules know is taken, then the next. What is left must look like a task, by its first words and by the model, either in the whole request or on its own. Otherwise everything goes to the assistant.

## Decision path

The existing accessibility read starts on partial speech. The session and screenshot facility warm separately. A final request starts one background prediction alongside the existing planner. The planner checks native and screen rules first. Only a miss can consume a prediction. Cancellation, changed front process, pending clarification, late worker or failed binding leaves the assistant path alone. A selected shortcut drops the prepared screen list. The first cold prediction can miss the deadline.

The classifier produces a distribution over 15 labels. The front kind interacts with bare search verbs. Explicit search destinations disable that interaction. The policy requires 0.90 confidence plus an independently bound, complete request. Ambiguous or conflicting searches defer. The classifier distinguishes Spotlight and in-page searches, but the fallback skips them when there is no trusted single action for the exact query. Chat search uses only the existing supported WhatsApp route. No speculative typing, app closing, submission, credential handling or destructive operations. The Rust planner checks negation, prose and prompt boundaries before short rules. With routing enabled, explicit public search destinations take priority over loose file matches. The forecast only supplies a bound shortcut if exact planning missed. Existing safety checks still run.

The `route-probe` JSON output includes the raw model decision (`model_label`, `probs`), policy label (`label`) and its probability (`confidence`). A deterministic override does not inflate confidence. Conservative binding reports `route`, `decision` and `actions`. A null action list grants no direct command, an empty list ignores speech and a singleton proposes one validated shortcut. Classifier accuracy does not measure actual shortcut coverage.

A prompt request adds `prompt_mode` set to `record` or `inline`. It never authorizes a direct operation. The Rust export `route_prompt_mode` is available as `coreRoutePromptMode(raw:)` after rebuilding the Swift bridge. The caller owns the recording workflow. This classifier does not start a microphone or send a prompt.

The probe skips exact planning. Apply proposed actions only to native misses. A request that would otherwise go to the assistant waits up to 60 ms for Scout. Anything else never waits. Real-world coverage can be lower than offline coverage.

## Reproduction

All examples, cue lists and weights are part of this repository, under the repository license. No pretrained weights or external corpus are used. Training used Python 3.14, NumPy 2.4.2, SciPy 1.17.0 and scikit-learn 1.8.0. The destination directory must be new to preserve prior runs. From the repository root on macOS run

```sh
source scripts/macos_toolchain.zsh
VECLIB_MAXIMUM_THREADS=1 OPENBLAS_NUM_THREADS=1 OMP_NUM_THREADS=1 \
  python3 training/route/train.py training/out/route-reproduction
cmp training/out/route-reproduction/route.json rust-core/models/route.json
cargo build --locked --release --manifest-path rust-core/Cargo.toml --bin route-probe
python3 training/route/verify.py training/out/route-reproduction/reference.jsonl rust-core/target/release/route-probe
echo '{"text":"search for invoices","front_kind":"finder","front_app":"Finder"}' | rust-core/target/release/route-probe
```

Numerical library or platform changes may alter the last digits of the quantized coefficients. The comparison script checks all class probabilities for the reference produced by the corresponding export.

The training split contains 29,983 synthetic utterance/context pairs. The 1,718 development pairs use separate wording and are used for feature selection, comparison and temperature fitting. Class weights are centered and divided by the fitted temperature before fixed-point quantization. Development results reflect model selection.

| Model | Development accuracy | Calibrated log loss |
|---|---:|---:|
| naive-bayes | 94.70% | 0.17428 |
| logistic | 96.80% | 0.09328 |

To measure the nonblocking deadline off-screen, build the release Rust bridge and pass only a synthetic JSONL fixture to the Swift test. The test alternates exact planning alone and alongside the production prediction worker. It measures the deadline at the end of Rust rule preparation. It does not capture screenshots, execute commands or call an assistant.

```sh
source scripts/macos_toolchain.zsh
zsh scripts/build_rust_core.sh --release
JARVIS_ROUTE_FIXTURE=training/out/route-reproduction/dev.jsonl \
  swift test --build-system native --filter RouteTiming
```
