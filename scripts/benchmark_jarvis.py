#!/usr/bin/env python3
"""Measure Jarvis: routing, speech, app memory and past use. Performs no commands.

  scripts/benchmark_jarvis.py routes speech app logs --output logs/benchmark.json

routes  time and accuracy of commands that need no model (labelled files in training/)
speech  the production speech worker replaying synthetic voices
app     fresh launches in test mode: startup, memory by phase, model latency
logs    timings of past spoken commands on this Mac; prints numbers, never words
"""
import argparse, array, collections, json, math, os, random, re, statistics, subprocess, tempfile, time, wave
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
APP = Path('/Applications/Jarvis.app')
MIB = 2 ** 20
LABELLED = ['novel', 'native_search', 'workspace', 'spotify_shuffle', 'system_volume']


def spread(values, digits=1):
    values = sorted(v for v in values if v is not None)
    if not values:
        return dict(n=0)
    def at(p): return round(values[max(0, math.ceil(len(values) * p) - 1)], digits)
    return dict(n=len(values), median=round(statistics.median(values), digits), p95=at(.95), min=at(0), max=at(1))


def route_rows(path):
    with open(path) as source:
        out = subprocess.run(['cargo', 'run', '--release', '--quiet', '--offline', '--locked', '--example', 'route_bench'],
                             cwd=ROOT / 'rust-core', stdin=source, capture_output=True, text=True, check=True).stdout
    return [json.loads(line) for line in out.splitlines()]


def fits(tool, args, actions):
    """Whether the direct plan is exactly the one asked for. Complex requests and chatter should get no plan."""
    if len(actions) != 1 or tool in ('ask_big_model', 'ignore'):
        return False
    action, quoted = actions[0].lower(), re.findall(r"'(.*)'", actions[0].lower())
    want = {k: str(v).lower() for k, v in args.items()}
    if tool in ('web_search', 'click', 'point', 'type_text', 'open_app', 'close_app'):
        start = dict(web_search='search google', click='mac: ui.click', point='mac: ui.point', type_text='mac: type.text', open_app='open ', close_app='close ')[tool]
        return action.startswith(start) and quoted == list(want.values())
    if tool == 'open_file':
        return want['name'] in action and want['folder'] in action
    if tool in ('set_volume', 'set_brightness'):
        return f"to {want['percent']}%" in action
    start = dict(scroll='mac: scroll.' + want.get('direction', ''), seek='mac: media.seek', timer='mac: timer.set', close_tab='mac: tab.close', reopen_tab='mac: tab.reopen',
                 pause_music='media: pause', next_track='media: next', open_folder='open folder', tile_window='mac: window.' + want.get('side', ''), screenshot='mac: screenshot', open_chat='mac: chat.open').get(tool)
    return bool(start) and action.startswith(start)


def routes():
    result = dict(sets={})
    timed = []
    for name in LABELLED:
        rows = [r for r in route_rows(ROOT / f'training/eval_{name}.jsonl') if r['exact'] is not None]
        wrong = [r for r in rows if r['direct'] and not r['exact']]
        result['sets'][name] = dict(cases=len(rows), correct=sum(r['exact'] for r in rows), passed_on=sum(not r['direct'] for r in rows), wrong=len(wrong),
                                    wrong_cases=[dict(text=r['text'], got=r['actions'], expected=r['expected']) for r in wrong])
    hard = [json.loads(line) for line in (ROOT / 'training/eval_small_brain.jsonl').read_text().splitlines()]
    score = collections.Counter()
    misses = []
    for case, row in zip(hard, route_rows(ROOT / 'training/eval_small_brain.jsonl'), strict=True):
        outcome = 'passed_on' if not row['direct'] else 'correct' if fits(case['tool'], case['args'], row['actions']) else 'wrong'
        score[outcome] += 1
        if outcome == 'wrong':
            misses.append(dict(text=case['text'], got=row['actions'], expected=case['tool']))
    result['messy'] = dict(cases=len(hard), **score, wrong_cases=misses)
    # A quarter of the phrases in the training data, for speed only.
    with tempfile.NamedTemporaryFile('w', suffix='.jsonl') as everything:
        for path in sorted((ROOT / 'dataset').glob('*.jsonl')):
            for line in path.read_text().splitlines()[::4]:
                text = json.loads(line).get('text') if line.strip() else None
                if isinstance(text, str):
                    everything.write(json.dumps(dict(text=text)) + '\n')
        everything.flush()
        timed = route_rows(everything.name)
    result['speed_us'] = spread([r['ns'] / 1000 for r in timed])
    result['direct_us'] = spread([r['ns'] / 1000 for r in timed if r['direct']])
    return result


def add_room(path):
    """Steady noise like a desk microphone's, and 0.4 s before the speaker presses stop."""
    with wave.open(str(path)) as clip:
        settings, voice = clip.getparams(), array.array('h', clip.readframes(clip.getnframes()))
    noise = random.Random(7)
    heard = array.array('h', (max(-32768, min(32767, round(v + noise.gauss(0, 210)))) for v in [*voice, *[0] * 6400]))
    with wave.open(str(path), 'wb') as clip:
        clip.setparams(settings)
        clip.writeframes(heard.tobytes())


def speech():
    from benchmark_speech_pipeline import run
    lines = subprocess.run(['cargo', 'test', '--release', '--offline', '--locked', '--no-run'], cwd=ROOT / 'stt-core', capture_output=True, text=True, check=True).stderr
    worker = ROOT / 'stt-core' / re.search(r'\((target/release/deps/jarvis_stt-\w+)\)', lines)[1]
    short = 'Open Safari and scroll down.'
    long = ('Please move the project review to Thursday at half past three. The design team still needs two days to finish the new screens, '
            'and the test results will arrive tomorrow morning. If the numbers look good, we can share the build with everyone before the weekend.')
    rows = []
    with tempfile.TemporaryDirectory() as folder:
        for voice, room in [(v, r) for v in ['Samantha', 'Daniel', 'Rishi'] for r in ['silent', 'noisy']]:
            place = Path(folder) / (voice + room)
            place.mkdir()
            for name, text in [('short', short), ('reference', long)]:
                (place / f'{name}.txt').write_text(text)
                subprocess.run(['say', '-v', voice, '-o', place / f'{name}.aiff', text], check=True)
                subprocess.run(['afconvert', '-f', 'WAVE', '-d', 'LEI16@16000', '-c', '1', place / f'{name}.aiff', place / f'{name}.wav'], check=True)
                if room == 'noisy':
                    add_room(place / f'{name}.wav')
            for model in ['fluid', 'moonshine']:
                row = run(argparse.Namespace(worker=worker, app=APP, whisper='', fixtures=place), model)
                rows.append(dict(voice=voice, room=room, **row))
                print(voice, room, model, 'done', flush=True)
    summary = {}
    for model, room in [(m, r) for m in ['fluid', 'moonshine'] for r in ['silent', 'noisy']]:
        for clip in ['short', 'long']:
            runs = [r['results'][clip] for r in rows if r['model'] == model and r['room'] == room]
            summary[f'{model}_{clip}' + ('_noisy' if room == 'noisy' else '')] = {key: spread([r[key] for r in runs], 3) for key in ['audio_s', 'first_partial_ms', 'stop_ms', 'wer', 'peak_mib', 'idle_mib', 'mean_cpu_percent']}
    return dict(summary=summary, runs=rows)


def app():
    from process_usage import Sample
    from benchmark_runtime import INTENT_COMMANDS, Runner
    rounds = []
    for number in range(3):
        data = Path(tempfile.mkdtemp(prefix='jarvis-bench-'))
        session = data / 'testing/session.json'
        start = time.monotonic()
        subprocess.run(['open', '-g', '-n', '-F', '--env', f'JARVIS_DATA_DIR={data}', '--env', 'JARVIS_INTENT_CACHE=0', '--env', 'JARVIS_RUST_PIPELINE=1',
                        str(APP), '--args', '--test-mode'], check=True)
        while not session.exists():
            if time.monotonic() - start > 45:
                raise RuntimeError('The test copy did not start.')
            time.sleep(.02)
        ready = (time.monotonic() - start) * 1000
        time.sleep(.2)
        pid, runner = json.loads(session.read_text())['pid'], Runner(session)
        sampler = Sample(pid)
        try:
            time.sleep(6)
            idle, _ = sampler.stage('idle', lambda: time.sleep(5))
            _, cold = sampler.stage('model_load', lambda: runner.run('open chrome', 'intent'))
            warm = []
            busy, _ = sampler.stage('model_busy', lambda: warm.extend(runner.run(t, 'intent')['elapsedMs'] for _ in range(3) for t in INTENT_COMMANDS))
            loaded, _ = sampler.stage('model_idle', lambda: time.sleep(4))
            after = None
            if number == 2:  # how long the memory stays
                since, base = time.monotonic(), loaded['footprint']
                sampler.phase = 'waiting'
                time.sleep(330)
                drop = next((r['t'] for r in sampler.rows if r['t'] > since and r['footprint'] < base * .9), None)
                after = dict(first_drop_s=drop and round(drop - since), end_mib=round(sampler.rows[-1]['footprint'] / MIB, 1))
            rounds.append(dict(ready_ms=ready, idle_mib=idle['footprint'] / MIB, idle_cpu=idle['cpu_percent'], cold_ms=cold['elapsedMs'], warm_ms=warm,
                               loaded_mib=loaded['footprint'] / MIB, loaded_cpu=loaded['cpu_percent'], peak_mib=max(r['footprint'] for r in sampler.rows) / MIB, busy_cpu=busy['cpu_percent'], released=after,
                               timeline=[[round(r['t'] - start, 1), round(r['footprint'] / MIB, 1), r['phase']] for r in sampler.rows[::50]]))
        finally:
            sampler.finish()
            os.kill(pid, 15)
        print('launch', number + 1, 'done', flush=True)
        time.sleep(1)
    result = {key: spread([r[key] for r in rounds]) for key in ['ready_ms', 'idle_mib', 'idle_cpu', 'cold_ms', 'loaded_mib', 'loaded_cpu', 'peak_mib', 'busy_cpu']}
    return dict(result, warm_ms=spread([w for r in rounds for w in r['warm_ms']]), released=rounds[-1]['released'], timeline=rounds[-1]['timeline'])


def kind(action):
    for start, name in [('Open the chat', 'Open a chat'), ('Open URL', 'Open a website'), ('Open folder', 'Open a folder'), ("Open '", 'Open or switch to an app'), ("Close '", 'Close an app'),
                        ('Scroll ', 'Scroll'), ('Search ', 'Web search'), ('Volume', 'Volume'), ('Take a screenshot', 'Screenshot'), ('Press ', 'Press a shortcut'), ('Click', 'Click by name'), ('Type ', 'Type text'),
                        ('Point ', 'Point at something'), ('Move ', 'Move a window'), ('Center ', 'Move a window'), ('Files:', 'Count or list files'), ('Settings', 'Open settings')]:
        if action.startswith(start):
            return name
    return 'Other'


def logs():
    folder = Path.home() / 'Library/Application Support/Jarvis/logs'
    def read(name):
        for line in (folder / name).read_text(errors='replace').splitlines() if (folder / name).exists() else []:
            try:
                yield json.loads(line)
            except ValueError:
                pass
    requests, plans = collections.defaultdict(dict), {}
    for name in ['pipeline.previous.jsonl', 'pipeline.jsonl']:
        for row in read(name):
            requests[row['request_id']].setdefault(row['stage'], row)
    for row in read('intent_router.jsonl'):
        if row.get('event') == 'plan':
            plans[row['request_id']] = row.get('actions') or []
    direct, assistant, by_kind, plan_ms, dictation, polish = [], [], collections.defaultdict(list), [], [], []
    def at(stages, name): return float(stages[name]['elapsed_ms'])
    for key, stages in requests.items():
        source = next(iter(stages.values()))['source']
        if source == 'live' and {'transcript_final', 'command_finished', 'route_selected', 'step_finished'} <= stages.keys() and stages['command_finished'].get('outcome') == 'success':
            took, branch = at(stages, 'command_finished') - at(stages, 'transcript_final'), stages['route_selected']['branch']
            if branch == 'assistant':
                assistant.append(took)
            elif branch in ('native', 'rule') and not any(a.startswith('AI query') for a in plans.get(key, [])):
                direct.append(took)
                if 'plan_ready' in stages and 'execution_started' in stages:
                    plan_ms.append(at(stages, 'plan_ready') - at(stages, 'execution_started'))
                if len(plans.get(key, [])) == 1:
                    by_kind[kind(plans[key][0])].append(took)
        if source == 'dictation' and {'capture_stopped', 'insert_finished'} <= stages.keys() and stages['insert_finished'].get('verification') == 'confirmed':
            dictation.append(at(stages, 'insert_finished') - at(stages, 'capture_stopped'))
            if stages.get('polish_finished', {}).get('outcome') == 'punctuation':
                polish.append(float(stages['polish_finished']['duration_ms']))
    text = (folder / 'commands.log').read_text(errors='replace')
    dates = [r['ts'][:10] for r in read('pipeline.previous.jsonl')][:1] + [r['ts'][:10] for r in read('pipeline.jsonl')][-1:]
    return dict(period=dates, direct_ms=spread(direct), assistant_ms=spread(assistant), planning_ms=spread(plan_ms), dictation_ms=spread(dictation), punctuation_ms=spread(polish),
                assistant_first_step_ms=spread([int(m) for m in re.findall(r'\[Assistant\] First step after (\d+) ms', text)]),
                by_kind={k: spread(v) for k, v in sorted(by_kind.items(), key=lambda kv: -len(kv[1]))})


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('parts', nargs='+', choices=['routes', 'speech', 'app', 'logs'])
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--app', type=Path, default=APP, help='the copy to test, installed one by default')
    args = parser.parse_args()
    globals()['APP'] = args.app.resolve()
    result = json.loads(args.output.read_text()) if args.output.exists() else {}
    for part in args.parts:
        result[part] = globals()[part]()
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(json.dumps(result, indent=1, ensure_ascii=False) + '\n')
    print('Saved', args.output)


if __name__ == '__main__':
    main()
