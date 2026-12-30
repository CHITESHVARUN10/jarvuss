#!/usr/bin/env python3
"""Build/stage native runtime assets using a development Python environment.
The app never invokes this script or installs Python at runtime.
"""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]


def run(*args, env=None):
    subprocess.run([str(a) for a in args], cwd=ROOT, check=True, env=env)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--destination", type=Path, required=True)
    args = p.parse_args()
    run("cargo", "build", "--locked", "--release", "--manifest-path", ROOT / "rust-core/Cargo.toml", "--bin", "jarvis-backend")
    # Cargo has now fetched the pinned SentencePiece source/notices, including
    # on a clean checkout; stage libraries before the helper is tested.
    run(sys.executable, ROOT / "scripts/stage_native_inference.py", "--destination", args.destination)
    run(sys.executable, ROOT / "scripts/test_native_backend.py",
        env=dict(os.environ, JARVIS_NATIVE_TEST_RUNTIME=str(args.destination.resolve())))
    metadata = json.loads(subprocess.check_output(["cargo", "metadata", "--locked", "--format-version", "1",
                                                  "--manifest-path", str(ROOT / "rust-core/Cargo.toml")], cwd=ROOT))
    rust_notices = args.destination / "notices/rust"
    for package in metadata["packages"]:
        directory = Path(package["manifest_path"]).parent
        if package.get("source") is None:
            continue
        for path in directory.rglob("*"):
            if path.is_file() and path.name.upper().startswith(("LICENSE", "LICENCE", "NOTICE", "COPYING")):
                target = rust_notices / (package["name"] + "-" + package["version"]) / path.relative_to(directory)
                target.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(path, target)
    print("Native runtime verified and staged")


if __name__ == "__main__":
    main()
