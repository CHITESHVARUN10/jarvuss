"""Check Rust/tokenizer parity on the complete exported development reference."""
import collections
import json
import subprocess
import sys
from pathlib import Path

reference = Path(sys.argv[1]).read_text()
output = subprocess.run([sys.argv[2]], input=reference, capture_output=True,
                        text=True, check=True).stdout.splitlines()
rows = list(map(json.loads, reference.splitlines()))
assert len(rows) == len(output)
decisions = collections.Counter()
for row, result in zip(rows, map(json.loads, output)):
    assert result['probs'].keys() == row['probs'].keys()
    assert max(abs(result['probs'][k] - p) for k, p in row['probs'].items()) < 1e-10, row
    decisions[result["route"]] += 1
    if result['decision'] != "assistant" and result['decision'] != row['label']:
        decisions['errors'] += 1
        print(row['text'], row['label'], result['decision'], result['confidence'])
print(f"Verified {len(rows)} rows. Before applying exact rules: {decisions}")
