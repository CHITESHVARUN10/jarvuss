"""Fit and calibrate two sparse classifiers on synthetic data only. No downloads."""
import argparse
import json
import re
from pathlib import Path

import numpy as np
from scipy.optimize import minimize_scalar
from scipy.special import log_softmax
from sklearn.feature_extraction import DictVectorizer
from sklearn.linear_model import LogisticRegression
from sklearn.naive_bayes import MultinomialNB

from examples import examples
from lexicon import CUES
from ways import WAYS, ways


def features(row):
    # Mirror route_model.rs. A context interaction with the search verb helps
    # distinguish a bare search from unrelated requests in the same app.
    words = re.findall("[a-z0-9]+", row["text"].lower().replace("'", "").replace("’", ""))
    out = {"first:" + words[0]: 1}
    for word in words:
        out["w:" + word] = 2
        padded = "_" + word + "_"
        for i in range(len(padded) - 2):
            out["c:" + padded[i:i + 3]] = .45
    for a, b in zip(words, words[1:]):
        out["b:" + a + " " + b] = 1
    phrase = " " + " ".join(words) + " "
    cues = {key for key, terms in CUES.items() if any(" " + t + " " in phrase for t in terms)}
    for key in cues:
        out["cue:" + key] = 4
    if "search" in cues:
        destinations = cues.intersection(("web", "here", "files", "spotlight", "commercial", "mine"))
        for key in destinations:
            out["place:" + key] = 5
        if not destinations and not cues.intersection(("compound", "negative", "reported", "vague", "ask", "analysis", "prompt")):
            out["front:" + row["front_kind"]] = 10
    if "compound" in cues and "negative" not in cues:
        out["sequence"] = 6
    if "negative" in cues and "compound" in cues:
        out["correction"] = 5
    return out


def train_ways():
    """A second, smaller question over the same features. Every tenth row only sets the temperature."""
    rows = ways()
    held = [r for i, r in enumerate(rows) if i % 10 == 0]
    rows = [r for i, r in enumerate(rows) if i % 10]
    vectorizer = DictVectorizer()
    x = vectorizer.fit_transform(map(features, rows))
    estimator = LogisticRegression(C=.2, max_iter=800, tol=1e-5)
    estimator.fit(x, [r["way"] for r in rows])
    assert list(estimator.classes_) == WAYS
    logits = vectorizer.transform(map(features, held)) @ estimator.coef_.T + estimator.intercept_
    targets = np.array([WAYS.index(r["way"]) for r in held])
    temp = minimize_scalar(lambda t: -log_softmax(logits / t, axis=1)[np.arange(len(targets)), targets].mean(), bounds=(.1, 25), method="bounded").x
    print(f"ways: {len(rows)} rows, held-out accuracy {(logits.argmax(axis=1) == targets).mean():.4f}, T={temp:.3f}")
    matrix = np.vstack([estimator.intercept_, estimator.coef_.T]) / temp
    matrix -= matrix.mean(axis=1, keepdims=True)
    matrix = np.rint(matrix * 1000).astype(int)
    assert abs(matrix).max() <= 32767
    # Weights this small change nothing and only make the file longer.
    kept = {name: row for name, row in zip(vectorizer.get_feature_names_out(), matrix[1:].tolist()) if max(map(abs, row)) >= 25}
    return dict(way_bias=matrix[0].tolist(), way_weights=kept)


def train(directory):
    directory.mkdir(parents=True, exist_ok=False)
    training, development = examples(), examples(True)
    seen = {r["text"] for r in training}
    development = [row for row in development if row["text"] not in seen]
    for name, data in (("train", training), ("dev", development)):
        (directory / (name + ".jsonl")).write_text("".join(json.dumps(r) + "\n" for r in data))

    vectorizer = DictVectorizer()
    x = vectorizer.fit_transform(map(features, training))
    y = [r["label"] for r in training]
    dev = vectorizer.transform(map(features, development))
    labels = sorted(set(y))
    targets = [labels.index(r["label"]) for r in development]
    print(f"train={len(training)}, development={len(targets)}, features={x.shape[1]}")
    candidates = {}
    for name, estimator in [
            ("naive-bayes", MultinomialNB(alpha=.4)),
            ("logistic", LogisticRegression(C=2, max_iter=1200, tol=1e-6))]:
        estimator.fit(x, y)
        assert list(estimator.classes_) == labels
        if name == "logistic":
            coef, bias = estimator.coef_, estimator.intercept_
        else:
            coef, bias = estimator.feature_log_prob_, estimator.class_log_prior_
        logits = dev @ coef.T + bias

        def nll(temp):
            return -log_softmax(logits / temp, axis=1)[np.arange(len(targets)), targets].mean()

        temp = minimize_scalar(nll, bounds=(.1, 25), method="bounded").x
        preds = logits.argmax(axis=1)
        accuracy = (preds == targets).mean()
        print(f"{name}: accuracy={accuracy:.5f} nll={nll(1):.5f} T={temp:.5f} calibrated_nll={nll(temp):.5f}")
        candidates[nll(temp)] = (coef, bias, temp)

    coef, bias, temp = candidates[min(candidates)]
    # Center across classes (softmax invariant), then quantize to signed i16.
    matrix = np.vstack([bias, coef.T]) / temp
    matrix -= matrix.mean(axis=1, keepdims=True)
    matrix = np.rint(matrix * 1000)
    assert abs(matrix).max() <= 32767
    weights = dict(zip(vectorizer.get_feature_names_out(), matrix[1:].astype(int).tolist()))
    artifact = dict(cues=CUES, labels=labels, bias=matrix[0].astype(int).tolist(), weights=weights, **train_ways())
    model = directory / "route.json"
    model.write_text(json.dumps(artifact, separators=(",", ":")) + "\n")
    print(f"{model.stat().st_size} bytes")
    post = log_softmax((dev @ matrix[1:] + matrix[0]) / 1000, axis=1)
    print(f"export nll={-post[np.arange(len(targets)), targets].mean():.5f}")
    with (directory / "reference.jsonl").open("w") as f:
        for row, logprobs in zip(development, post):
            print(json.dumps(dict(**row, probs=dict(zip(labels, np.exp(logprobs).tolist())))), file=f)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("output", type=Path)
    train(parser.parse_args().output)
