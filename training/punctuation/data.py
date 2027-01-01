"""Public text turned into what a speech recognizer hands over: words without marks, plus the marks they had."""
import bz2, functools, gzip, hashlib, json, math, random, re
from pathlib import Path

MARKS = {"": 0, ",": 1, ".": 2, "?": 3}
NAMES = re.compile(r"^[a-z]+(?:['’-][a-z]+)*$")
SKIP = re.compile(r"```|https?://|www\.|[<>{}|\\=_*#`\[\]~^@$]|[^\x00-\x7F–—’‘“”…éèüöäñç]")


def words(text):
    """[(spoken word, case label, mark label)], or None for text nobody would dictate."""
    out = []
    for raw in text.replace("…", ".").replace("—", ", ").replace(" – ", ", ").replace(" - ", ", ").split():
        word = raw.strip("\"“”‘()'")
        base = word.rstrip(".,?!:;\"”)'")
        tail = word[len(base):]
        base = base.replace("’", "'")
        if not base:
            if out and raw in {",", ".", "?", "!"}:
                out[-1] = (*out[-1][:2], MARKS.get(raw, 2))
            continue
        mark = next((c for c in tail if c in ".?!,:;"), "")
        mark = {"!": ".", ";": ".", ":": ","}.get(mark, mark)
        if re.search(r"[^A-Za-z0-9éèüöäñç'.,%/&+-]", base):
            return None
        letters = re.sub(r"[^A-Za-z]", "", base)
        if not letters or letters.islower():
            case = 0
        elif letters.isupper() and len(letters) > 1:
            case = 1
        elif letters[0].isupper() and letters[1:].islower():
            case = 2
        else:
            case = 3
        out.append((base.lower(), case, MARKS[mark]))
    return out


def clean(text):
    """One flowing passage with proper marks, or nothing."""
    text = re.sub(r"\s+", " ", text).strip()
    if SKIP.search(text) or not text or text[-1] not in ".?!" or not text[0].isupper():
        return None
    spoken = words(text)
    if not spoken or len(spoken) < 3 or len(spoken) > 400:
        return None
    # Long text without any stop was written carelessly and would teach that.
    stops = sum(m >= 2 for _, _, m in spoken)
    if not stops or len(spoken) / stops > 45 or sum(c == 1 for _, c, _ in spoken) > max(3, len(spoken) * .2):
        return None
    if re.search(r"(?<![\w.'])i(?![\w.])", text):
        return None
    return spoken


def held_out(key):
    """Whole conversations go to one side, so no test text has a sibling in training."""
    return int(hashlib.sha256(key.encode()).hexdigest(), 16) % 20 == 0


def prompts(folder):
    with gzip.open(Path(folder) / "oasst.jsonl.gz", "rt") as file:
        for line in file:
            row = json.loads(line)
            if row.get("lang") != "en" or row.get("deleted"):
                continue
            kind = "prompt" if row["role"] == "prompter" else "answer"
            for part in row["text"].split("\n"):
                spoken = clean(re.sub(r"^\s*(?:\d+[.)]|[-*•])\s+", "", part))
                if spoken:
                    yield kind, held_out(row["message_tree_id"]), spoken


def dialogue(folder):
    import pyarrow.parquet as parquet
    for name, test in (("soda_valid.parquet", False), ("soda_test.parquet", True)):
        for turns in parquet.read_table(Path(folder) / name, columns=["dialogue"])["dialogue"].to_pylist():
            # Every second speaker's turns, as one person talking.
            for who in (0, 1):
                spoken = clean(" ".join(turns[who::2]))
                if spoken:
                    yield "talk", test, spoken


def sentences(folder):
    with bz2.open(Path(folder) / "tat.bz2", "rt") as file:
        for line in file:
            number, _, text, *_ = line.split("\t")
            spoken = clean(text)
            if spoken:
                yield "sentence", held_out(str(int(number) // 50)), spoken


class Pieces:
    """The model's own subwords: the best-scoring split of each word, as sherpa-onnx does it."""
    def __init__(self, vocab):
        self.score, self.number = {}, {}
        for number, line in enumerate(Path(vocab).read_text(encoding="utf-8").splitlines()):
            piece, score = line.split("\t")
            self.score[piece], self.number[piece] = float(score), number
        self.longest = max(map(len, self.score))
        self.encode = functools.lru_cache(200_000)(self._encode)

    def _encode(self, word):
        text, best = "▁" + word, [(0.0, 0, 0)]
        for end in range(1, len(text) + 1):
            options = [(best[end - 1][0] - 20, end - 1, 0)]
            for start in range(max(0, end - self.longest), end):
                score = self.score.get(text[start:end])
                if score is not None and text[start:end] not in ("<unk>", "<s>", "</s>"):
                    options.append((best[start][0] + score, start, self.number[text[start:end]]))
            best.append(max(options))
        out, end = [], len(text)
        while end:
            _, start, number = best[end]
            out.append(number)
            end = start
        return tuple(reversed(out))
