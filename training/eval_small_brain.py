"""Local routing benchmark. Python 3.10+, stdlib only. Never dispatches a call."""
import argparse
import json
import math
import random
import socket
import statistics
import subprocess
import time
import urllib.error
import urllib.request
from contextlib import contextmanager
from pathlib import Path

OLLAMA = "http://127.0.0.1:11434"
FIELDS = {
    "open_app": "name", "close_app": "name", "open_chat": "app person",
    "web_search": "query", "open_folder": "folder", "open_file": "folder name",
    "click": "label", "point": "label", "type_text": "text", "scroll": "direction",
    "seek": "seconds", "timer": "seconds", "set_volume": "percent",
    "set_brightness": "percent", "pause_music": "", "next_track": "",
    "reopen_tab": "", "close_tab": "", "screenshot": "scope",
    "tile_window": "side", "volume_status": "", "ask_big_model": "", "ignore": "",
}
OPTIONS = {"scroll": ["up", "down", "top", "bottom"],
           "screenshot": ["window", "full", "selection"], "tile_window": ["left", "right"]}
PROMPT = """Route Mac voice input to ONE JSON object. Use the tool name as the key. Allowed keys and values:
open_app: app name to launch or switch to
close_app: app name to quit
open_chat: [app, person]
web_search: Google query
open_folder: folder name
open_file: [folder, file name]
click: button label only
point: label to highlight
type_text: exact dictated text
scroll: up/down/top/bottom
seek: relative seconds (negative back)
timer: seconds
set_volume: sound percent
set_brightness: screen percent
screenshot: window/full/selection
tile_window: left/right for current window
pause_music, next_track, reopen_tab, close_tab, volume_status: null
ignore: null for chatter, quoted commands, negations or no request
ask_big_model: null for complex, ambiguous, unsupported or multiple requests, writing or sending.
If unsure use ask_big_model. Correct speech errors. Use JSON numbers for seconds and percent. No extra keys."""
DEMOS = """
start up the books app => {"open_app":"Books"}
find the chess club chat in Signal => {"open_chat":["Signal","chess club"]}
put my audio at thirty => {"set_volume":30}
rewind by a minute => {"seek":-60}
show me where the share icon is => {"point":"share"}
bring back that tab => {"reopen_tab":null}
draft a weekly update => {"ask_big_model":null}
I used to work in sales => {"ignore":null}"""


def value_schema(tool):
    fields = FIELDS[tool]
    if not fields:
        return {"type": "null"}
    if tool in OPTIONS:
        return {"enum": OPTIONS[tool]}
    if fields in ("seconds", "percent"):
        return {"type": "integer"}
    if " " in fields:
        return {"type": "array", "items": {"type": "string"}, "minItems": 2, "maxItems": 2}
    return {"type": "string"}


SCHEMA = {"oneOf": [
    {"type": "object", "properties": {t: value_schema(t)},
     "required": [t], "additionalProperties": False} for t in FIELDS
]}


def request(base, path, payload=None):
    body = None if payload is None else json.dumps(payload).encode()
    req = urllib.request.Request(base + path, body, {"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=45) as response:
        return json.load(response)


def predict(base, model, text, shots):
    messages = [{"role": "system", "content": PROMPT + (DEMOS if shots else "")},
                {"role": "user", "content": text}]
    if base == OLLAMA:
        data = dict(model=model, messages=messages, stream=False, format=SCHEMA, keep_alive="2m",
                    options=dict(temperature=0, num_predict=48, num_ctx=2048))
        if model.startswith("qwen3.5"):
            data["think"] = False
        return request(base, "/api/chat", data)["message"]["content"]
    fmt = {"type": "json_schema", "json_schema": {"name": "call", "schema": SCHEMA}}
    data = dict(messages=messages, response_format=fmt, temperature=0, max_tokens=48)
    return request(base, "/v1/chat/completions", data)["choices"][0]["message"]["content"]


def cases():
    rows = [json.loads(line) for line in Path(__file__).with_suffix(".jsonl").read_text().splitlines()]
    random.Random(42).shuffle(rows)
    return rows


def installed_gguf(tag):
    """Read the text model only, skipping any separate vision projector."""
    manifest = request(OLLAMA, "/api/show", {"model": tag})["modelfile"]
    for line in manifest.splitlines():
        if line.startswith("FROM "):
            path = Path(line[5:].strip())
            if path.is_file():
                return path
    raise SystemExit("Cannot locate a local GGUF. Provide --gguf explicitly.")


@contextmanager
def runtime(model, gguf):
    """Use one idle local Ollama instance, or own a loopback-only llama.cpp server."""
    try:
        loaded = request(OLLAMA, "/api/ps")["models"]
    except urllib.error.URLError:
        if not gguf:
            raise
        loaded = []
    if loaded:
        raise SystemExit("Ollama is busy. Run again when the loaded model has expired.")
    if not gguf:
        try:
            yield OLLAMA, None
        finally:
            request(OLLAMA, "/api/generate", dict(model=model, keep_alive=0))
        return

    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    base = f"http://127.0.0.1:{port}"
    command = ["llama-server", "-m", str(gguf), "--host", "127.0.0.1", "--port", str(port),
               "-c", "2048", "-np", "1", "-t", "4", "--reasoning", "off", "--jinja"]
    with subprocess.Popen(command + ["-lv", "2"], stdout=subprocess.DEVNULL) as proc:
        try:
            for _ in range(600):
                if proc.poll() is not None:
                    raise RuntimeError("llama-server exited during startup")
                try:
                    if request(base, "/health").get("status") == "ok":
                        break
                except urllib.error.URLError:
                    pass
                time.sleep(0.05)
            else:
                raise TimeoutError("llama-server did not become ready")
            yield base, proc.pid
        finally:
            proc.terminate()
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()


def canonical(tool, args):
    if tool == "type_text":
        return tool, args
    return tool, {k: " ".join(v.casefold().split()) if isinstance(v, str) else v
                  for k, v in args.items()}


def decode(output):
    """Reject malformed and truncated responses before scoring."""
    try:
        obj = json.loads(output)
    except (ValueError, TypeError):
        return None
    if not isinstance(obj, dict) or len(obj) != 1:
        return None
    tool, value = next(iter(obj.items()))
    if tool not in FIELDS:
        return None
    keys = FIELDS[tool].split()
    if not keys:
        return (tool, {}) if value is None else None
    if tool in OPTIONS and value not in OPTIONS[tool]:
        return None
    if FIELDS[tool] in ("seconds", "percent"):
        if type(value) is not int:
            return None
    elif len(keys) == 2:
        if not isinstance(value, list) or len(value) != 2 or not all(isinstance(v, str) for v in value):
            return None
        return canonical(tool, dict(zip(keys, value)))
    elif not isinstance(value, str):
        return None
    return canonical(tool, {keys[0]: value})


DEFER = ("ask_big_model", {})
IGNORE = ("ignore", {})


def score(rows, calls, times):
    gold = [canonical(r["tool"], r["args"]) for r in rows]
    local = [g not in (DEFER, IGNORE) for g in gold]
    matches = [p == g for p, g in zip(calls, gold, strict=True)]
    wrong = sum(not m and p not in (DEFER, IGNORE, None) for m, p in zip(matches, calls))
    return dict(
        n=len(rows), tool=sum(bool(p and p[0] == g[0]) for p, g in zip(calls, gold)),
        exact=sum(matches), local_exact=sum(m and l for m, l in zip(matches, local)),
        local_n=sum(local), wrong=wrong, wrong_pct=round(100*wrong/len(rows), 1),
        handed_off=sum(m and g == DEFER for m, g in zip(matches, gold)), big_n=gold.count(DEFER),
        ignored=sum(m and g == IGNORE for m, g in zip(matches, gold)), chatter_n=gold.count(IGNORE),
        total_deferred=calls.count(DEFER), invalid=calls.count(None),
        median_ms=round(statistics.median(times)), p95_ms=round(sorted(times)[math.ceil(.95*len(times))-1]),
    )


def report(rows, results):
    for shots, (calls, times) in results.items():
        print(json.dumps(dict(shots=shots, **score(rows, calls, times))), flush=True)
    if len(results) == 2:
        (a, ta), (b, tb) = results.values()
        agreed = [x if x and x == y else DEFER for x, y in zip(a, b)]
        paired = [x+y for x, y in zip(ta, tb)]
        print(json.dumps(dict(shots="agreement", timing="sum of separate passes",
                              **score(rows, agreed, paired))))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group()
    source.add_argument("--model", help="run an installed tag through Ollama's chat API")
    source.add_argument("--gguf", type=Path, help="local model for llama-server")
    source.add_argument("--installed", help="use llama-server with an installed tag (default qwen3.5:2b)")
    parser.add_argument("--shots", choices=["0", "8", "both"], default="both")
    parser.add_argument("--limit", type=int, default=120)
    parser.add_argument("--misses", action="store_true", help="only rows sent to the model in the Rust audit")
    parser.add_argument("--verbose", action="store_true", help="print each raw model reply")
    args = parser.parse_args()
    if args.limit < 1:
        parser.error("limit must be positive")
    if not args.model and not args.gguf:
        args.gguf = installed_gguf(args.installed or "qwen3.5:2b")
    rows = [r for r in cases() if not args.misses or r["rule_miss"]][:args.limit]
    results = {}
    start = time.perf_counter()
    with runtime(args.model, args.gguf) as (base, pid):
        for shots in ([0, 8] if args.shots == "both" else [int(args.shots)]):
            predict(base, args.model, "open contacts please", shots)
            if not results:
                print(json.dumps(dict(first_ms=round(1000*(time.perf_counter()-start)))), flush=True)
            calls, times = [], []
            for row in rows:
                before = time.perf_counter()
                output = predict(base, args.model, row["text"], shots)
                elapsed = 1000 * (time.perf_counter() - before)
                times.append(elapsed)
                calls.append(decode(output))
                if args.verbose:
                    print(json.dumps(dict(shots=shots, text=row["text"], output=output, ms=elapsed)), flush=True)
            results[shots] = calls, times
            if pid:
                rss = subprocess.check_output(["ps", "-o", "rss=", "-p", str(pid)])
                print(json.dumps(dict(rss_mib=round(int(rss)/1024))))
            else:
                print(json.dumps(dict(ollama_mib=round(request(base, "/api/ps")["models"][0]["size"]/2**20))))
    report(rows, results)


if __name__ == "__main__":
    main()
