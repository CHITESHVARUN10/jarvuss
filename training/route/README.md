# Offline route experiment

The feature is off by default. Set `JARVIS_ROUTE_MODEL=1` at launch to try it with assistant mode and final live speech. Earlier partial commands, typed requests, saved routines and the assistant-off T5 path keep their existing behavior. The build embeds one JSON artifact including the vocabulary and the tokenizer's phrase groups. There is no runtime model download, external library or Python process.

## Decision path

The existing accessibility read starts on partial speech. The session and screenshot facility warm separately. A final request starts one background prediction alongside the existing planner. The planner checks native and screen rules first. Only a miss can consume a ready prediction. A lock miss, cancellation, changed front process, pending clarification, late worker or failed binding leaves the assistant path alone. A selected shortcut drops the prepared screen list. The first cold prediction can miss the deadline.

The classifier produces a distribution over 14 labels. The front kind interacts with bare search verbs. Explicit search destinations disable that interaction. The policy requires 0.90 confidence plus an independently bound, complete request. Ambiguous or conflicting searches defer. The classifier distinguishes Spotlight and in-page searches, but the fallback skips them when there is no trusted single action for the exact query. Chat search uses only the existing supported WhatsApp route. No speculative typing, app closing, submission, credential handling or destructive operations. The model cannot override an existing rule, including a mistaken one. Existing safety checks still run.

The output of `route-probe` distinguishes raw classification (`label`, `confidence`, `probs`) from fallback behavior (`route`, `decision`, `actions`). A null action list delegates, an empty list ignores speech and a singleton is a proposed shortcut. The probe skips the exact planner. Combine the decision with the planner only on rule misses. This estimates an upper bound on fallback coverage because the live planner never waits.

## Reproduction

All examples, cue lists and weights are local to this experiment under the repository license. No pretrained weights or external corpus are used. Training used Python 3.14, NumPy 2.4.2, SciPy 1.17.0 and scikit-learn 1.8.0. The destination directory must be new to preserve prior runs. From the repository root on macOS run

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

The training split contains 23,556 synthetic utterance/context pairs. The 1,189 development pairs use separate patterns and slots, and were used for feature selection, comparison and temperature fitting. Multinomial naive Bayes achieved 89.07% development accuracy and 0.3833 calibrated log loss. Multinomial logistic regression achieved 94.53% and 0.1393. The latter won by log loss. Per-class weights are centered and divided by the fitted temperature before fixed-point quantization. Development results do not estimate performance on real speech.

To measure the nonblocking deadline off-screen, build the release Rust bridge and pass only a synthetic JSONL fixture to the Swift test. The test alternates exact planning alone and alongside the production prediction worker. It measures the deadline at the end of Rust rule preparation. It does not capture screenshots, execute commands or call an assistant.

```sh
source scripts/macos_toolchain.zsh
zsh scripts/build_rust_core.sh --release
JARVIS_ROUTE_FIXTURE=training/out/route-reproduction/dev.jsonl \
  swift test --build-system native --filter RouteTiming
```
