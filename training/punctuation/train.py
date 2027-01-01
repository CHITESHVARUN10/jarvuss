"""Continue training Comma on real prompts and dialogue: train.py <folder with the original model and data/> <out>."""
import argparse, collections, itertools, pickle, random, time
from pathlib import Path
import torch
from torch import nn
from data import Pieces, dialogue, prompts, sentences
from model import Comma

torch.backends.mkldnn.enabled = False
LIMIT = 198  # sherpa-onnx feeds at most 200 pieces, with both ends


def load(folder):
    cache = folder / "rows.pkl"
    if not cache.exists():
        rows = collections.defaultdict(list)
        for kind, test, spoken in itertools.chain(prompts(folder / "data"), dialogue(folder / "data"), sentences(folder / "data")):
            rows[kind, test].append(spoken)
        cache.write_bytes(pickle.dumps(dict(rows)))
    return pickle.loads(cache.read_bytes())


def passage(rng, rows, kinds, weights):
    """What one dictation could be: one text, several after another, or one that stops or starts in the middle."""
    kind = rng.choices(kinds, weights)[0]
    pool, out = rows[kind, False], []
    want = rng.choice([1, 1, 2, 3, 5, 8]) if kind == "sentence" else rng.choice([1, 1, 1, 2])
    for _ in range(want):
        out += rng.choice(pool)
    if rng.random() < .12:
        out = out[rng.randrange(len(out)):] or out
    if rng.random() < .12:
        end = rng.randrange(1, len(out) + 1)
        # Cut off in the middle: there is no mark to learn at the cut.
        out = out[:end - 1] + [(*out[end - 1][:2], out[end - 1][2] if out[end - 1][2] else -100)]
    # A mark that the speech model already wrote stays in the text and is not asked for again.
    return out


def encode(pieces, spoken):
    ids, first, case, mark = [1], [0], [-100], [-100]
    for word, c, m in spoken:
        sub = pieces.encode(word)
        if len(ids) + len(sub) > LIMIT:
            break
        first.append(len(ids)); ids += sub; case.append(c); mark.append(m)
    first.append(len(ids)); ids.append(2); case.append(-100); mark.append(-100)
    return ids, first, case, mark


def batch(items, device):
    wide, long = max(len(i[0]) for i in items), max(len(i[1]) for i in items)
    # Few different shapes keep the GPU from preparing each one again.
    wide, long = -(-wide // 40) * 40, -(-long // 40) * 40

    def pad(at, size, fill):
        return torch.tensor([i[at] + [fill] * (size - len(i[at])) for i in items], device=device)
    return pad(0, wide, 0), pad(1, long, 0), torch.tensor([len(i[1]) for i in items], device=device), pad(2, long, -100), pad(3, long, -100)


@torch.no_grad()
def scores(model, pieces, rows, device):
    model.eval()
    hit, said, real, case, total = (collections.Counter() for _ in range(5))
    for at in range(0, len(rows), 64):
        tokens, first, lengths, cases, marks = batch([encode(pieces, r) for r in rows[at:at + 64]], device)
        c, m = model(tokens, first, lengths)
        ok = marks >= 0
        for name, test in ((",", lambda x: x == 1), ("stop", lambda x: x >= 2), ("?", lambda x: x == 3)):
            a, b = test(m.argmax(-1)) & ok, test(marks) & ok
            hit[name] += int((a & b).sum()); said[name] += int(a.sum()); real[name] += int(b.sum())
        big = (c.argmax(-1) > 0) & ok; should = (cases > 0) & ok
        hit["Aa"] += int((big & should).sum()); said["Aa"] += int(big.sum()); real["Aa"] += int(should.sum())
    model.train()
    return {n: round(200 * hit[n] / max(1, said[n] + real[n]), 1) for n in (",", "stop", "?", "Aa")}


def main():
    ask = argparse.ArgumentParser()
    ask.add_argument("folder", type=Path); ask.add_argument("out", type=Path)
    ask.add_argument("--minutes", type=float, default=20); ask.add_argument("--rate", type=float, default=6e-4); ask.add_argument("--seed", type=int, default=7)
    given = ask.parse_args()
    random.seed(given.seed); torch.manual_seed(given.seed)
    rng, device = random.Random(given.seed), "mps" if torch.backends.mps.is_available() else "cpu"
    given.out.mkdir(parents=True, exist_ok=False)
    pieces, rows = Pieces(given.folder / "bpe.vocab"), load(given.folder)
    print({k: len(v) for k, v in rows.items()}, device, flush=True)
    model = Comma().read(given.folder / "model.onnx").to(device)
    # Half of the unseen side chooses the best moment. The other half is only for the final comparison (compare.py).
    dev = {k: [r for i, r in enumerate(rows[k, True]) if i % 2 == 0][:1200] for k in ("prompt", "talk", "sentence")}
    for kind, part in dev.items():
        print("before", kind, scores(model, pieces, part, device), flush=True)
    kinds, weights = ("prompt", "answer", "talk", "sentence"), (.34, .16, .35, .15)
    best, start, step = 0, time.time(), 0
    adam = torch.optim.AdamW(model.parameters(), lr=given.rate, weight_decay=.01)
    loss_case, loss_mark = nn.CrossEntropyLoss(ignore_index=-100), nn.CrossEntropyLoss(ignore_index=-100)
    total = torch.zeros((), device=device)
    checked = start
    while (part := (time.time() - start) / (given.minutes * 60)) < 1:
        for group in adam.param_groups:
            group["lr"] = given.rate * min(1, (step + 1) / 200) * (1 - part) + 1e-6
        texts = sorted((encode(pieces, passage(rng, rows, kinds, weights)) for _ in range(512)), key=lambda i: len(i[1]))
        groups = [texts[i:i + 64] for i in range(0, 512, 64)]
        rng.shuffle(groups)
        for group in groups:
            tokens, first, lengths, cases, marks = batch(group, device)
            case, mark = model(tokens, first, lengths)
            loss = loss_mark(mark.flatten(0, 1), marks.flatten()) + .5 * loss_case(case.flatten(0, 1), cases.flatten())
            adam.zero_grad(); loss.backward()
            nn.utils.clip_grad_norm_(model.parameters(), 1.)
            adam.step(); total += loss.detach(); step += 1
        if time.time() - checked > 90 or step < 9:
            checked = time.time()
            now = {k: scores(model, pieces, part, device) for k, part in dev.items()}
            value = sum(w * sum(now[k].values()) for k, w in (("prompt", 2), ("talk", 1), ("sentence", 1)))
            print(f"{time.time() - start:5.0f}s step {step} loss {float(total) / step:.3f}", now, "best" if value > best else "", flush=True)
            if value > best:
                best = value
                torch.save({k: v.cpu() for k, v in model.state_dict().items()}, given.out / "best.pt")
    model.load_state_dict(torch.load(given.out / "best.pt")); model.cpu().write(given.folder / "model.onnx", given.out / "model.onnx")
    from onnxruntime.quantization import QuantType, quantize_dynamic
    quantize_dynamic(given.out / "model.onnx", given.out / "model.int8.onnx", weight_type=QuantType.QUInt8)
    print("done", (given.out / "model.int8.onnx").stat().st_size, flush=True)


if __name__ == "__main__":
    main()
