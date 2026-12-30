#!/usr/bin/env python3
"""Download the same pinned models offered by Jarvis Setup."""
import argparse
import concurrent.futures
import hashlib
import json
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parent.parent
MANIFEST = ROOT / "Sources/JarvisMacOS/UI/Desktop/Assets/speech-models.json"


def verified(path, expected):
    if not path.is_file():
        return False
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest() == expected


def install(model, root):
    revision = model["files"][0]["sha256"][:16]
    destination = root / model["id"] / revision
    destination.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=destination.parent) as temporary:
        stage = Path(temporary)
        modified = False
        for asset in model["files"]:
            saved, target = destination / asset["name"], stage / asset["name"]
            target.parent.mkdir(parents=True, exist_ok=True)
            if verified(saved, asset["sha256"]):
                target.hardlink_to(saved)
                continue
            modified = True
            print(f"{model['name']}: downloading {asset['name']}", flush=True)
            subprocess.run(["curl", "-fLsS", "--retry", "2", "--max-time", "1800",
                            asset["url"], "-o", str(target)], check=True)
            if not verified(target, asset["sha256"]):
                raise ValueError(f"Checksum failed for {asset['name']}")
        if modified:
            destination.mkdir(exist_ok=True)
            for asset in model["files"]:
                target = destination / asset["name"]
                target.parent.mkdir(parents=True, exist_ok=True)
                (stage / asset["name"]).replace(target)
        print(f"{model['name']}: verified at {destination}", flush=True)


def main():
    models = {model["id"]: model for model in json.loads(MANIFEST.read_text())}
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--destination", type=Path, required=True)
    parser.add_argument("models", nargs="+", choices=["all", *models])
    args = parser.parse_args()
    selected = list(models) if "all" in args.models else list(dict.fromkeys(args.models))
    with concurrent.futures.ThreadPoolExecutor(max_workers=3) as executor:
        list(executor.map(lambda model: install(models[model], args.destination), selected))


if __name__ == "__main__":
    main()
