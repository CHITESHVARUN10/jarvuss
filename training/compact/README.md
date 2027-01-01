# Cue, the command model

The embedded model is the default when assistant mode is off. Launch the app with `JARVIS_INTENT_MODEL=t5` to use T5 instead. The existing `off` option still disables model use. An explicit backend URL still selects the HTTP client. Compact mode does not load the T5 model, check for T5 updates during parsing or call ONNX Runtime. It needs no runtime Python, weights download or external tokenizer. Both sets of weights remain available on disk in this experiment.

## Design

The same Rust tokenizer and clause splitter serve training and inference. Conjunctions outside quoted text with a command verb on the right start a new clause. A pooled word, bigram, character trigram and cue representation predicts one of 46 intents per clause: the 45 of the v5 schema and `chat.play_message`. The two candidates use a linear softmax head or a learned 64-unit ReLU layer followed by softmax. First-layer coefficients are signed fixed-point integers. A separate binary logistic head labels source tokens, and maximum-scoring contiguous spans supply literal arguments. App aliases, numbers, search engines, URLs and file query fields use deterministic resolution. The schema's native-only families emit an empty argument object for the existing mapper. The engine never runs an action.

Unbound fields reject the entire answer. Indirect requests and negations use the corpus convention of `ai.query` with the original utterance. A negated live request is suppressed before screen or app overrides. The schema and offline planner use the delegation label for scoring. No actual assistant response is tested. The native service keeps its existing JSON response, confidence gate at 0.75, mapping, truncation and fallback checks. In compact mode ambiguous first rules defer to inference. A rejected compact plan falls through to delegation. The previous permissive word matchers cannot re-enter after abstention. Confidence is a development fit for exact ordered JSON correctness, using the minimum and clipped mean log-odds across clauses, log chain length and whether copying was needed. An exact app alias in a single named operation or an explicit supported web query contributes extra evidence before fitting the calibrator. The existing planner, safety checks and executor remain in charge.

## Reproduction

Use the repository root on macOS. It uses only the repository's synthetic `dataset/train*.jsonl` shards, the negative examples from `training/route/examples.py` and new generated examples in `corpus.py`, `variants.py` and `messages.py`. It reads no personal utterances. The code, new synthetic examples and learned parameters use the repository's Apache 2.0 license. No external pretrained model, corpus or teacher is used. Training used Python 3.14, NumPy 2.4.2, SciPy 1.17.0 and scikit-learn 1.8.0.

Choose a fresh run directory. Regeneration preserves previous runs.

```sh
source scripts/macos_toolchain.zsh
nice -n 15 cargo build --locked --release --manifest-path rust-core/Cargo.toml --bin compact-probe
export OPENBLAS_NUM_THREADS=1 VECLIB_MAXIMUM_THREADS=1 OMP_NUM_THREADS=1
run=training/out/compact-reproduction
nice -n 15 python3 -B training/compact/train.py "$run"
cmp "$run/compact.json" rust-core/models/compact.json
python3 -B training/compact/verify.py "$run"
echo '"open Notes then set volume to 35"' | rust-core/target/release/compact-probe
```

The trainer saves each architecture and its predictions. Alternating development rows fit confidence and select the winner by full ordered exact matches minus accepted errors. The voice message rows are left out of both, because they are uniform and would make the confidence too generous; they are scored on their own. Development results reflect model selection. Compare on a fresh independent set. Different numerical libraries can change coefficients. Use `compact-probe --model path/to/compact.json` to test a new export without altering the embedded model. After intentionally changing embedded weights, rebuild the native bridge with `zsh scripts/build_rust_core.sh --release` before building Swift.

## Limitations

A fixed app vocabulary cannot handle every installed app. A missed clause boundary or incorrect span can change a plan. The model covers the v5 schema and playing voice messages. Its synthetic confidence fit may transfer poorly to natural speech. The probe emits empty token ID arrays because this parser does not decode a token sequence. Use the gated and fully mapped results as well as raw accuracy when considering deployment.

## Selection run

The corpus builder reads train shards 001–079, makes a seeded development split and adds synthetic controls, noncommands, app aliases, named destinations, noisy transcripts and chains. Only clauses aligned to the expected count enter training. Both candidates share the tokenizer, resolver and span tagger. The previous challenge set informed the implementation and is spent for independent evaluation.

The voice message round added `messages.py`: requests to play a recording in a chat, songs with similar names, and requests to send, record or read a message. Training used 43,190 clauses. Results below use the architecture selection half, and 72 separate voice message rows.

| Candidate | Count | Ordered exact | Ordered names | Accepted | Accepted wrong | Bytes |
|---|---:|---:|---:|---:|---:|---:|
| Linear | 1,678 | 1,472 | 1,518 | 1,425 | 76 | 1,668,900 |
| Neural | 1,678 | 1,473 | 1,520 | 1,475 | 107 | 2,615,702 |
| Linear, voice messages | 72 | 62 | 62 | 42 | 2 | |
| Neural, voice messages | 72 | 58 | 58 | 53 | 7 | |

The selected linear artifact includes its vocabulary, biases, copy head and calibrator. Tokenization logic is part of the Rust binary. Selecting compact changes the native first rules and fallback behavior as well as the model. For attribution, score both parsers with baseline and revised rules separately.
