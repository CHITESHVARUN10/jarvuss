#!/usr/bin/env python3
"""Watch the running Jarvis app and its helpers. Reads counters only.

  scripts/benchmark_live_memory.py --seconds 900 --output logs/live-memory.json
"""
import argparse, json, subprocess, time
from pathlib import Path

from benchmark_release_comparison import usage
from benchmark_speech_pipeline import process_tree


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--seconds', type=float, default=900)
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    found = subprocess.run(['pgrep', '-f', '/Applications/Jarvis.app/Contents/MacOS/Jarvis$'], capture_output=True, text=True).stdout.split()
    if not found:
        raise SystemExit('Jarvis is not running.')
    app, rows, end = int(found[0]), [], time.time() + args.seconds
    while time.time() < end:
        try:
            main_use = usage(app)
        except ProcessLookupError:
            break
        helpers = []
        for pid in process_tree(app)[1:]:
            try:
                helpers.append(usage(pid))
            except ProcessLookupError:
                pass
        row = [round(time.time(), 2), main_use['footprint'], sum(h['footprint'] for h in helpers),
               main_use['cpu_ns'] + sum(h['cpu_ns'] for h in helpers), len(helpers)]
        rows.append(row)
        if len(rows) % 40 == 0:
            args.output.write_text(json.dumps(dict(peak_footprint=main_use['peak_footprint'], columns=['time', 'app', 'helpers', 'cpu_ns', 'helper_count'], rows=rows)))
        time.sleep(.25)
    args.output.write_text(json.dumps(dict(peak_footprint=main_use['peak_footprint'], columns=['time', 'app', 'helpers', 'cpu_ns', 'helper_count'], rows=rows)))


if __name__ == '__main__':
    main()
