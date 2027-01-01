"""Train both candidate architectures and calibrate complete ordered responses."""
import argparse
import json
from pathlib import Path
import subprocess

import numpy as np
from sklearn.feature_extraction import DictVectorizer
from sklearn.linear_model import LogisticRegression
from sklearn.neural_network import MLPClassifier

from corpus import ROOT, build

PROBE = ROOT / "rust-core/target/release/compact-probe"


def write(path, value):
    path.write_text(json.dumps(value, ensure_ascii=False, separators=(",", ":")) + "\n")


def lines(rows):
    return "".join(json.dumps(row, ensure_ascii=False) + "\n" for row in rows)


def matrix(features):
    vocab = DictVectorizer()
    data = vocab.fit_transform(features)
    keep = np.asarray((data > 0).sum(axis=0)).ravel() >= 3
    return data[:, keep], vocab.get_feature_names_out()[keep]


def training_data(path):
    # Stream the serving tokenizer's output to bound peak trainer memory.
    def examples():
        with path.open() as source:
            with subprocess.Popen([PROBE, "--features"], stdin=source, stdout=subprocess.PIPE) as p:
                for line in p.stdout:
                    yield json.loads(line)
            if p.returncode:
                raise RuntimeError("feature extraction failed")

    labels, span_labels, span_features = [], [], []

    def features():
        for example in examples():
            clauses.write(json.dumps({"text": example["text"]}) + "\n")
            labels.append(example["name"])
            for x, y in example["spans"]:
                span_features.append(x)
                span_labels.append(y)
            yield example["x"]

    with (path.parent / "clauses.jsonl").open("w") as clauses:
        x, keys = matrix(features())
    sx, skeys = matrix(span_features)
    print("Clauses", x.shape, "span tokens", sx.shape, flush=True)
    tagger = LogisticRegression(C=2, max_iter=150, tol=1e-5).fit(sx, span_labels)
    return x, labels, keys, layer(skeys, tagger.coef_.T, tagger.intercept_)


def layer(keys, weights, bias):
    quant = np.round(weights * 1024)
    assert np.max(np.abs(quant)) < 32768
    return dict(weights={str(k): w.tolist() for k, w in zip(keys, quant.astype("int16")) if w.any()},
                bias=bias.tolist())


def export(model, keys, tagger):
    out = None
    if isinstance(model, MLPClassifier):
        first = layer(keys, model.coefs_[0], model.intercepts_[0])
        out = (model.coefs_[1].round(8).tolist(), model.intercepts_[1].tolist())
    else:
        first = layer(keys, model.coef_.T, model.intercept_)
    return dict(labels=model.classes_.tolist(), encoder=first, output=out, copy=tagger,
                calibration=[0, 1, 0, 0, 0])


def predict(path, dev):
    run = subprocess.run([PROBE, "--model", path], input=lines(x["text"] for x in dev),
                         text=True, capture_output=True, check=True)
    rows = [json.loads(s) for s in run.stdout.splitlines()]
    assert len(rows) == len(dev)
    for pred, gold in zip(rows, dev):
        assert pred["text"] == gold["text"]
        g = pred.get("generation", {})
        yield dict(**gold, predicted=json.loads(g.get("raw", "[]")),
                   signal=pred.get("signal", [0, 0, 0, 1]), confidence=g.get("confidence", 0))


def assess(rows):
    ok = np.array([r["predicted"] == r["intents"] for r in rows])
    conf = np.array([r["confidence"] for r in rows])
    names = sum([i["name"] for i in r["predicted"]] == [i["name"] for i in r["intents"]] for r in rows)
    return dict(n=len(rows), exact=int(ok.sum()), names=names, accepted=int((conf >= .75).sum()),
                accepted_wrong=int((~ok & (conf >= .75)).sum()), brier=float(((conf - ok)**2).mean()))


def fit(dest, x, labels, keys, tagger, dev):
    # Separate the rows used for confidence fitting from architecture selection.
    metrics = {}
    for name, classifier in [
        ("linear", LogisticRegression(C=2, max_iter=140, tol=2e-5)),
        ("neural", MLPClassifier(hidden_layer_sizes=(64,), batch_size=512, max_iter=25,
                                 activation="relu", learning_rate_init=.012, random_state=54,
                                 n_iter_no_change=4, tol=.0005))]:
        print("Fitting", name, flush=True)
        model = export(classifier.fit(x, labels), keys, tagger)
        initial = dest / (name + "-uncalibrated.json")
        write(initial, model)
        rows = [r for r in predict(initial, dev) if not r.get("extra")]
        usable = [r for r in rows[::2] if r["predicted"] and r["signal"][3] > -10]
        calib = LogisticRegression(C=1).fit([r["signal"] for r in usable],
                                            [r["intents"] == r["predicted"] for r in usable])
        model["calibration"] = [float(calib.intercept_[0]), *calib.coef_[0].tolist()]
        path = dest / (name + ".json")
        write(path, model)
        result = list(predict(path, dev))
        (dest / (name + "-dev.jsonl")).write_text(lines(result))
        metrics[name] = dict(**assess([r for r in result if not r.get("extra")][1::2]), voice_messages=assess([r for r in result if r.get("extra")]), size=path.stat().st_size, calibration=model["calibration"])
        print(name, metrics[name], flush=True)
    # Doing the wrong thing with confidence costs as much as a right answer gains.
    winner = max(metrics, key=lambda name: metrics[name]["exact"] - metrics[name]["accepted_wrong"])
    print("Selected", winner)
    write(dest / "metrics.json", dict(candidates=metrics, selected=winner))
    (dest / "compact.json").write_bytes((dest / (winner + ".json")).read_bytes())


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=False)
    train, dev = build()
    (args.output / "train.jsonl").write_text(lines(train))
    (args.output / "dev.jsonl").write_text(lines(dev))
    fit(args.output, *training_data(args.output / "train.jsonl"), dev)


if __name__ == "__main__":
    main()
