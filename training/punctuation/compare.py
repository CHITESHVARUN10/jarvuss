"""Two punctuation models on text neither saw, run the way the app runs them: compare.py <folder> <old.onnx> <new.onnx>."""
import collections, sys, time
from pathlib import Path
import numpy as np, onnxruntime
from data import Pieces
from train import encode, load

folder = Path(sys.argv[1])
pieces, rows = Pieces(folder / "bpe.vocab"), load(folder)
# The even rows chose the best moment in training.
parts = {kind: [r for i, r in enumerate(rows[kind, True]) if i % 2][:400] for kind in ("prompt", "talk", "sentence")}
for path in sys.argv[2:]:
    options = onnxruntime.SessionOptions()
    options.intra_op_num_threads, options.log_severity_level = 2, 3
    session = onnxruntime.InferenceSession(path, options)
    print(path, Path(path).stat().st_size)
    for kind, texts in parts.items():
        hit, said, real, times = collections.Counter(), collections.Counter(), collections.Counter(), []
        for text in texts:
            ids, first, case, mark = encode(pieces, text)
            tokens, valid = np.zeros((1, 200), np.int32), np.zeros((1, 200), np.int32)
            tokens[0, :len(ids)], valid[0, first] = ids, 1
            start = time.perf_counter()
            c, m, _ = session.run(None, {"token_ids": tokens, "valid_ids": valid, "label_lens": np.array([len(first)], np.int32)})
            times.append(time.perf_counter() - start)
            c, m, case, mark = c.argmax(-1), m.argmax(-1), np.array(case[1:-1]), np.array(mark[1:-1])
            inside = np.arange(len(mark)) < len(mark) - 1  # the last stop is easy
            for name, a, b in ((",", m == 1, mark == 1), ("stop inside", (m >= 2) & inside, (mark >= 2) & inside), ("?", m == 3, mark == 3), ("Aa", c > 0, case > 0)):
                hit[name] += (a & b).sum(); said[name] += a.sum(); real[name] += b.sum()
        print(f"  {kind:9}", {n: round(200 * hit[n] / max(1, said[n] + real[n]), 1) for n in real}, f"{1000 * np.median(times):.1f} ms")
