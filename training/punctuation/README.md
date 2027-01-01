# Comma, trained further on dictation

Comma adds punctuation and capital letters. It started as [Edge-Punct-Casing](https://github.com/frankyoujian/Edge-Punct-Casing)
(Apache 2.0), a small CNN-BiLSTM. These scripts continue its training on text that sounds like dictation. The network, the file
format, the size (7.5 MB) and the time per text (about 3 ms) stay the same, so the app needs no change.

| Unseen text (F1, 0–100) | Original | Retrained |
|---|---|---|
| Prompts people wrote: question marks | 55 | 90 |
| Prompts: sentence ends inside the text | 63 | 73 |
| Prompts: commas / capitals | 40 / 84 | 45 / 87 |
| Conversation: question marks | 80 | 92 |
| Conversation: sentence ends inside | 83 | 93 |
| Conversation: commas / capitals | 63 / 91 | 84 / 96 |
| Single sentences: capitals | 98 | 97 |

Whole conversations were held out. Half of them chose the best moment of the training, the other half gave these numbers.
People place commas in typed prompts loosely, which keeps that score low for both.

## Data

Put these in `data/` of a work folder, next to `model.onnx` and `bpe.vocab` from the original archive:

- `oasst.jsonl.gz`: [OpenAssistant oasst1](https://huggingface.co/datasets/OpenAssistant/oasst1), `2023-04-12_oasst_ready.messages.jsonl.gz`, Apache 2.0
- `soda_valid.parquet`, `soda_test.parquet`: [SODA](https://huggingface.co/datasets/allenai/soda), CC BY 4.0
- `tat.bz2`: [Tatoeba](https://tatoeba.org/en/downloads) English sentences, CC BY 2.0 FR

Nothing from a user's own dictation is used.

## Run

```sh
python3.11 -m venv venv && venv/bin/pip install torch numpy onnx onnxruntime pyarrow
venv/bin/python train.py <work folder> <new output folder> --minutes 25
venv/bin/python compare.py <work folder> <original model.int8.onnx> <new model.int8.onnx>
```

Copy the new `model.int8.onnx` to `training/out/comma/`. `scripts/build_speech_runtime.zsh` then uses it. That folder is not in
Git, so everyone else builds with the original.
