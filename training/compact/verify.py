"""Compare the embedded Rust model with the chosen development predictions."""
from pathlib import Path
import argparse
import json
import subprocess

ROOT = Path(__file__).resolve().parents[2]


def verify(row, schema):
    assert isinstance(row, list)
    for action in row:
        assert set(action) == {"name", "args"}
        spec = schema[action["name"]]
        args = action["args"]
        assert args.keys() == set(spec["args"])
        for name, value in args.items():
            expected = str if spec["types"][name] == "str" else int
            assert type(value) is expected
            assert name not in spec.get("enums", {}) or value in spec["enums"][name]


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("run", type=Path)
    args = parser.parse_args()
    schema = json.loads((ROOT / "training/intent_schema.json").read_text())["intents"]
    metrics = json.loads((args.run / "metrics.json").read_text())
    path = args.run / (metrics["selected"] + "-dev.jsonl")
    reference = list(map(json.loads, path.read_text().splitlines()))
    embedded = ROOT / "rust-core/models/compact.json"
    assert embedded.read_bytes() == (args.run / "compact.json").read_bytes()
    assert embedded.stat().st_size <= 25_000_000
    assert set(json.loads(embedded.read_text())["labels"]) == set(schema)
    probe = ROOT / "rust-core/target/release/compact-probe"
    result = subprocess.run([probe], input="".join(json.dumps(r["text"]) + "\n" for r in reference),
                            stdout=subprocess.PIPE, text=True, check=True)
    actual = list(map(json.loads, result.stdout.splitlines()))
    assert len(actual) == len(reference)
    for raw, ref in zip(actual, reference):
        assert raw["text"] == ref["text"]
        g = raw.get("generation", {})
        assert abs(g.get("confidence", 0) - ref["confidence"]) < 1e-10
        output = json.loads(g.get("raw", "[]"))
        verify(output, schema)
        assert output == ref["predicted"]
    print(f"{len(actual)} development predictions, schemas and confidence scores verified")


if __name__ == "__main__":
    main()
