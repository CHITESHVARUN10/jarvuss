#!/bin/zsh
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT_DIR/scripts/macos_toolchain.zsh"
CACHE="$ROOT_DIR/.build/speech-runtime-dev"
OUT="$ROOT_DIR/.build/speech-runtime"
mkdir -p "$CACHE" "$OUT"

fetch() {
  local dest="$CACHE/$1" url="$2" digest="$3"
  if [[ ! -f "$dest" ]] || ! print -r -- "$digest  $dest" | shasum -a 256 -c - >/dev/null; then
    curl -fLsS --retry 2 "$url" -o "$dest.part"
    print -r -- "$digest  $dest.part" | shasum -a 256 -c -
    mv "$dest.part" "$dest"
  fi
}

if [[ "$(uname -m)" != arm64 ]]; then
  print -u2 "The alternative speech runtimes require Apple silicon."
  exit 1
fi

fetch moonshine.tar.gz "https://github.com/moonshine-ai/moonshine/releases/download/v0.1.6/moonshine-voice-macos-arm64.tar.gz" \
  809555a4e2c9a6972c0960a4cbf08b95121763ca17bce69f817adaac3b804fd0
fetch sherpa.tar.bz2 "https://github.com/k2-fsa/sherpa-onnx/releases/download/v2.0.3/sherpa-onnx-v2.0.3-osx-arm64-shared-no-tts-lib.tar.bz2" \
  fb8854a17d2abd0704217da577a555a6b4b949f509f54f6e5386ded7c74b8818
fetch sherpa-c-api.h "https://raw.githubusercontent.com/k2-fsa/sherpa-onnx/v2.0.3/sherpa-onnx/c-api/c-api.h" \
  1f738de63a206328253ff471edda96b011fa1bd6f2a028f82967a7761abc2edd
fetch Moonshine-LICENSE.txt "https://raw.githubusercontent.com/moonshine-ai/moonshine/v0.1.6/LICENSE" \
  fa7d1174dd8af6a7cd280be20b80d10095ed4c19b5b20b61a7715c3ad790dc5f
fetch Sherpa-ONNX-LICENSE.txt "https://raw.githubusercontent.com/k2-fsa/sherpa-onnx/v2.0.3/LICENSE" \
  cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30

fetch sherpa-ort-notices.zip "https://github.com/csukuangfj/onnxruntime-libs/releases/download/v1.28.2/onnxruntime-osx-arm64-1.28.2.zip" \
  d9e5c0c79929e201f5b8eb095e6809a91ce78be9866a1bca0dfab7e20b40ae40
unzip -p "$CACHE/sherpa-ort-notices.zip" '*/LICENSE' > "$OUT/ONNXRuntime-LICENSE.txt"
unzip -p "$CACHE/sherpa-ort-notices.zip" '*/ThirdPartyNotices.txt' > "$OUT/ONNXRuntime-ThirdPartyNotices.txt"

tar -xzf "$CACHE/moonshine.tar.gz" -C "$CACHE"
tar -xjf "$CACHE/sherpa.tar.bz2" -C "$CACHE"
MOON="$CACHE/moonshine-voice-macos-arm64"
SHERPA="$CACHE/sherpa-onnx-v2.0.3-osx-arm64-shared-no-tts-lib"
SOURCE="$ROOT_DIR/scripts/speech-runtime/recognize.cpp"
"$CXX" -std=c++17 -O2 -DJARVIS_MOONSHINE -I"$MOON/include" "$SOURCE" "$MOON/lib/libmoonshine.a" \
  -framework Foundation -framework CoreML -framework Accelerate -o "$OUT/JarvisMoonshine"
"$CXX" -std=c++17 -O2 -I"$CACHE" "$SOURCE" -L"$SHERPA/lib" -lsherpa-onnx-c-api \
  -Wl,-rpath,@loader_path -o "$OUT/JarvisOfflineSpeech"
cp "$ROOT_DIR/scripts/speech-runtime/cpu-session.conf" "$OUT/"
cp "$SHERPA/lib/libsherpa-onnx-c-api.dylib" "$SHERPA/lib/libonnxruntime.dylib" "$OUT/"
cp "$CACHE/"{Moonshine,Sherpa-ONNX}-LICENSE.txt "$OUT/"
