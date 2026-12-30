"""Where Jarvis keeps its files."""
from __future__ import annotations

import os
from pathlib import Path


def data_directory() -> Path:
    return Path(os.environ.get("JARVIS_DATA_DIR", "~/Library/Application Support/Jarvis")).expanduser()
