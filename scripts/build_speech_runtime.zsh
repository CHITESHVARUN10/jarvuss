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
  print -u2 "The speech runtime requires Apple silicon."
  exit 1
fi

fetch sherpa.tar.bz2 "https://github.com/k2-fsa/sherpa-onnx/releases/download/v2.0.3/sherpa-onnx-v2.0.3-osx-arm64-shared-no-tts-lib.tar.bz2" \
  fb8854a17d2abd0704217da577a555a6b4b949f509f54f6e5386ded7c74b8818
fetch Sherpa-ONNX-LICENSE.txt "https://raw.githubusercontent.com/k2-fsa/sherpa-onnx/v2.0.3/LICENSE" \
  cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30

fetch edge-punct.tar.bz2 "https://github.com/k2-fsa/sherpa-onnx/releases/download/punctuation-models/sherpa-onnx-online-punct-en-2024-08-06.tar.bz2" \
  9f5e5a72c7d2829635bd074fce92b6bbd5b78da8a52e7ad8ed1be933f366b99d
fetch Edge-Punct-Casing-LICENSE.txt "https://raw.githubusercontent.com/frankyoujian/Edge-Punct-Casing/c154bf777427f4549dfb56a0e9f696aae6136616/LICENSE" \
  c71d239df91726fc519c6eb72d318ec65820627232b2f796219e87dcf35d0ab4

fetch sherpa-ort-notices.zip "https://github.com/csukuangfj/onnxruntime-libs/releases/download/v1.28.2/onnxruntime-osx-arm64-1.28.2.zip" \
  d9e5c0c79929e201f5b8eb095e6809a91ce78be9866a1bca0dfab7e20b40ae40
unzip -p "$CACHE/sherpa-ort-notices.zip" '*/LICENSE' > "$OUT/ONNXRuntime-LICENSE.txt"
unzip -p "$CACHE/sherpa-ort-notices.zip" '*/ThirdPartyNotices.txt' > "$OUT/ONNXRuntime-ThirdPartyNotices.txt"

tar -xjf "$CACHE/sherpa.tar.bz2" -C "$CACHE"
SHERPA="$CACHE/sherpa-onnx-v2.0.3-osx-arm64-shared-no-tts-lib"
xcrun swiftc -O -target "arm64-apple-macosx$MACOSX_DEPLOYMENT_TARGET" "$ROOT_DIR/scripts/speech-runtime/recognize.swift" -o "$OUT/JarvisSpeech"
# The punctuation step still uses the sherpa-onnx library.
cp "$SHERPA/lib/libsherpa-onnx-c-api.dylib" "$SHERPA/lib/libonnxruntime.dylib" "$OUT/"
cp "$CACHE/Sherpa-ONNX-LICENSE.txt" "$OUT/"
rm -f "$OUT/"{JarvisPunctuation,JarvisMoonshine,JarvisOfflineSpeech,cpu-session.conf,Moonshine-LICENSE.txt}
punct_dir=./sherpa-onnx-online-punct-en-2024-08-06
tar -xjf "$CACHE/edge-punct.tar.bz2" -C "$CACHE" "$punct_dir/model.int8.onnx" "$punct_dir/bpe.vocab" "$punct_dir/README.md"
mkdir -p "$ROOT_DIR/.build/punctuation-model"
cp "$CACHE/$punct_dir/"{model.int8.onnx,bpe.vocab,README.md} "$ROOT_DIR/.build/punctuation-model/"
cp "$CACHE/Edge-Punct-Casing-LICENSE.txt" "$ROOT_DIR/.build/punctuation-model/"
# The version trained further on dictation (training/punctuation) stays on the owner's Mac. Everyone else gets the original.
if [[ -f "$ROOT_DIR/training/out/comma/model.int8.onnx" ]]; then
  cp "$ROOT_DIR/training/out/comma/model.int8.onnx" "$ROOT_DIR/.build/punctuation-model/"
fi
