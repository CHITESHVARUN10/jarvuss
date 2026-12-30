"""Run with a built helper, model name, model directory and optional 16 kHz mono f32le speech clip."""
import argparse
import select
import struct
import subprocess
from pathlib import Path


def packet(audio):
    return struct.pack("<I", len(audio) // 4) + audio


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("helper")
    parser.add_argument("model", choices=("parakeet",))
    parser.add_argument("directory")
    parser.add_argument("speech", type=Path, nargs="?")
    args = parser.parse_args()
    cmd = [args.helper, args.model, args.directory]
    ready = subprocess.run(cmd + ["prepare"], capture_output=True, timeout=180)
    assert ready.returncode == 0 and not ready.stdout, ready.stderr
    cmd.append("chunks")
    with subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as proc:
        def request(audio):
            proc.stdin.write(packet(audio))
            proc.stdin.flush()
            assert select.select([proc.stdout], [], [], 30)[0], "Missing response"
            line = proc.stdout.readline().decode("utf-8")
            assert line.endswith("\n") and "\r" not in line, line
            return line.strip()

        try:
            if args.speech:
                speech = args.speech.read_bytes()
                assert 0 < len(speech) <= 240_000 * 4 and len(speech) % 4 == 0
                text = request(speech)
                assert text
            for count in (1, 32_000, 240_000, 240_001, 336_000):
                assert request(bytes(count * 4)) == ""
            if args.speech:
                assert request(speech) == text
                if len(speech) <= 6 * 16_000 * 4:
                    pause = bytes(21 * 16_000 * 4 - 2 * len(speech))
                    combined = request(speech + pause + speech)
                    assert len(combined.split()) >= 2 * len(text.split()) - 1, combined
            proc.stdin.close()
            assert proc.wait(timeout=10) == 0 and not proc.stdout.read()
        finally:
            if proc.poll() is None:
                proc.kill()

    for data in (b"\x01", bytes(4), struct.pack("<I", 336_001), packet(bytes(16))[:-1]):
        result = subprocess.run(cmd, input=data, capture_output=True, timeout=30)
        assert result.returncode == 1 and result.stderr and not result.stdout, result


if __name__ == "__main__":
    main()
