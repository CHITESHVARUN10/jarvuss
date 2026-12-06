#!/usr/bin/env python3
"""Sample production STT workers while a test capture source replays WAV audio."""
import argparse
import ctypes
import json
import os
from pathlib import Path
import re
import statistics
import subprocess
import sys
import threading
import time
import wave

from benchmark_release_comparison import lib, usage

lib.proc_listchildpids.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_int]


def process_tree(pid):
    children = (ctypes.c_int * 32)()
    count = max(0, lib.proc_listchildpids(pid, children, ctypes.sizeof(children)))
    return [pid, *[child for child in children[:count] if child]]


def words(text):
    return re.findall(r"\w+", text.lower().replace("’", "").replace("'", ""))


def word_error(reference, transcript):
    target = words(reference)
    distance = list(range(len(target) + 1))
    for i, word in enumerate(words(transcript), 1):
        row = [i]
        for j, expected in enumerate(target):
            row.append(min(row[-1] + 1, distance[j + 1] + 1, distance[j] + (word != expected)))
        distance = row
    return distance[-1] / len(target)


def run(args, model):
    env = dict(os.environ, JARVIS_BENCH_MODEL=model, JARVIS_BENCH_APP=str(args.app.resolve()),
               JARVIS_BENCH_WHISPER=str(args.whisper), JARVIS_BENCH_SHORT=str(args.fixtures/'short.wav'),
               JARVIS_BENCH_LONG=str(args.fixtures/'reference.wav'))
    process = subprocess.Popen([str(args.worker.resolve()), 'speech_pipeline_fixture', '--ignored', '--nocapture'],
                               env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    stage = 'startup'
    samples = []
    results = {}

    def read():
        nonlocal stage
        for line in process.stdout:
            if line.startswith('BENCH '):
                stage = line.split()[1]
            elif line.startswith('BENCH_RESULT '):
                _, clip, stop, partial, transcript = line.rstrip().split(maxsplit=4)
                reference = args.fixtures / ('short.txt' if clip == 'short' else 'reference.txt')
                transcript = json.loads(transcript)
                results[clip] = dict(stop_ms=int(stop), first_partial_ms=None if partial == '-' else int(partial),
                                     transcript=transcript, wer=word_error(reference.read_text(), transcript))
            elif 'panicked' in line or 'Error' in line:
                print(line.rstrip(), file=sys.stderr, flush=True)

    reader = threading.Thread(target=read)
    reader.start()
    cpu = {}
    while process.poll() is None:
        processes = {}
        for pid in process_tree(process.pid):
            try:
                data = usage(pid)
            except ProcessLookupError:
                continue
            cpu[pid] = data['cpu_ns']
            processes[pid] = data
        if processes:
            samples.append(dict(stage=stage, t=time.monotonic(), cpu_s=sum(cpu.values()) / 1e9,
                                footprint=sum(p['footprint'] for p in processes.values()),
                                rss=sum(p['rss'] for p in processes.values()),
                                helpers=len(processes) - 1))
        time.sleep(.025)
    reader.join()
    if process.returncode or len(results) != 2:
        raise RuntimeError(f'{model}: benchmark did not produce both transcripts')

    def idle(phase):
        return round(statistics.median(row['footprint'] for row in samples if row['stage'] == phase) / 2**20, 1)

    for clip, result in results.items():
        capture = [row for row in samples if row['stage'] == clip + '_record']
        stop = [row for row in samples if row['stage'] == clip + '_stop']
        idle_rows = [row for row in samples if row['stage'] == clip + '_idle']
        active = capture + stop
        beginning = capture[0]['cpu_s']
        ending = idle_rows[0]['cpu_s']
        result.update(peak_mib=round(max(row['footprint'] for row in active) / 2**20, 1),
                      peak_rss_mib=round(max(row['rss'] for row in active) / 2**20, 1),
                      cpu_s=round(ending - beginning, 3),
                      stop_cpu_s=round(max(0, ending - capture[-1]['cpu_s']), 3),
                      idle_mib=idle(clip + '_idle'),
                      helper_idle=max(row['helpers'] for row in idle_rows))
        with wave.open(str(args.fixtures / ('short.wav' if clip == 'short' else 'reference.wav'))) as wav:
            result['audio_s'] = round(wav.getnframes() / wav.getframerate(), 3)
        result['mean_cpu_percent'] = round(100 * result['cpu_s'] / (result['audio_s'] + result['stop_ms']/1000), 1)
    return dict(model=model, idle_cold_mib=idle('idle_cold'), results=results)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for option in ['worker', 'app', 'whisper', 'fixtures', 'output']:
        parser.add_argument('--' + option, required=True, type=Path)
    parser.add_argument('--models', nargs='+', default=['whisper', 'moonshine', 'speedasr', 'fluid'])
    args = parser.parse_args()
    rows = []
    for model in args.models:
        print(f'Running {model}', flush=True)
        row = run(args, model)
        rows.append(row)
        args.output.write_text(json.dumps(rows, indent=2) + '\n')
        print(json.dumps(row), flush=True)


if __name__ == '__main__':
    main()
