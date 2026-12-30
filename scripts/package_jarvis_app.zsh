#!/bin/zsh
set -euo pipefail
export MACOSX_DEPLOYMENT_TARGET=26.0

REFRESH_FRONTEND=0
OPEN_APP=1
INSTALL_APP=0
SPEECH_MODELS=()
for option in "$@"; do
  case "$option" in
    --refresh-app) REFRESH_FRONTEND=1 ;;
    --no-open) OPEN_APP=0 ;;
    --install) INSTALL_APP=1 ;;
    --speech-models=*) speech_selection="${option#--speech-models=}"; SPEECH_MODELS+=("${(@s:,:)speech_selection}") ;;
    *) echo "Usage: $0 [--refresh-app] [--install] [--no-open] [--speech-models=all|moonshine,fluid]" >&2; exit 2 ;;
  esac
done

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="$ROOT_DIR/.build/release"
APP_BUNDLE="$ROOT_DIR/.build/Jarvis.app"
APP_CONTENTS="$APP_BUNDLE/Contents"
APP_MACOS="$APP_CONTENTS/MacOS"
APP_RESOURCES="$APP_CONTENTS/Resources"
BACKEND_SRC="$ROOT_DIR/backend"
BACKEND_DEST="$APP_RESOURCES/backend"

cd "$ROOT_DIR"

# A refresh reuses native cores and updates the app/helper/assets. Configuration
# import stays exclusive to a full package; development tools live outside the app.
if (( REFRESH_FRONTEND )); then
  if [[ ! -f "$APP_CONTENTS/Info.plist" || ! -d "$BACKEND_DEST" || ! -d "$ROOT_DIR/STTCore.xcframework" || ! -d "$ROOT_DIR/RustCore.xcframework" ]]; then
    echo "No complete existing bundle/native cores. Run full packaging first." >&2
    exit 1
  fi
fi
source "$ROOT_DIR/scripts/macos_toolchain.zsh"
./scripts/build_speech_runtime.zsh
if (( ${#SPEECH_MODELS} )); then
  python3 scripts/install_speech_models.py --destination "$ROOT_DIR/.build/speech-weights" "${SPEECH_MODELS[@]}"
fi

./scripts/prepare_native_runtime.zsh

if (( ! REFRESH_FRONTEND )); then
# ── Rust STT core → STTCore.xcframework + Swift bridge (required by swift build) ──
./scripts/build_stt.sh --release
fi

# ── Rust command core → RustCore.xcframework + UniFFI bindings (linked into the app) ──
./scripts/build_rust_core.sh --release

swift build -c release --build-system native

# The helper remains a separate authenticated process for database connections
# (credentials and tests). Spotify uses only native macOS controls.
cargo build --locked --release --manifest-path "$ROOT_DIR/rust-core/Cargo.toml" --bin jarvis-backend

NEW_BIN="$BUILD_DIR/jarvis"

# ── Always refresh the bundle binary — the cmp -s shortcut skips real
# rebuilds when only non-Swift inputs changed (bridge regen, Info.plist,
# embedded resources), leaving users on a stale binary that still logs
# old errors like "Missing NSMicrophoneUsageDescription".
mkdir -p "$APP_MACOS" "$BACKEND_DEST"
cp "$NEW_BIN" "$APP_MACOS/Jarvis"
DESKTOP_ASSETS="$BUILD_DIR/JarvisMacOS_JarvisMacOS.bundle"
[[ -s "$DESKTOP_ASSETS/Assets/index.html" ]] || { echo "Desktop interface assets are missing." >&2; exit 1; }
mkdir -p "$APP_RESOURCES/JarvisMacOS_JarvisMacOS.bundle"
rsync -a --delete "$DESKTOP_ASSETS/" "$APP_RESOURCES/JarvisMacOS_JarvisMacOS.bundle/"
cp "$ROOT_DIR/rust-core/target/release/jarvis-backend" "$APP_MACOS/JarvisBackend"
chmod +x "$APP_MACOS/JarvisBackend"
chmod +x "$APP_MACOS/Jarvis"

cp "$ROOT_DIR/scripts/start_backend.sh" "$APP_MACOS/start_backend.sh"
chmod +x "$APP_MACOS/start_backend.sh"

# Refresh builds must ship updated weights as well as updated app/helper code.
# Keep this outside dependency installation and configuration migration.
if [[ -d "$BACKEND_SRC/models" ]]; then
  mkdir -p "$BACKEND_DEST/models"
  echo "[Package] Syncing intent model ($(du -sh "$BACKEND_SRC/models" | awk '{print $1}'))..."
  rsync -a --delete "$BACKEND_SRC/models/" "$BACKEND_DEST/models/"
fi

# Older versions could leave a voice profile here. It must never ship.
rm -f "$BACKEND_DEST/embeddings.npy" "$BACKEND_DEST/voice_profiles.npy" "$BACKEND_DEST/voice_profiles.lock"

# Ship only native inference libraries and models.
# The old development Python environment was retained outside the bundle by
# prepare_native_runtime.zsh before this cleanup. User data lives elsewhere.
rm -rf "$BACKEND_DEST/venv" "$BACKEND_DEST/__pycache__" "$BACKEND_DEST/build" "$BACKEND_DEST/dist"
rm -f "$BACKEND_DEST"/*.py(N) "$BACKEND_DEST"/*.pyc(N) "$BACKEND_DEST/requirements.txt" "$BACKEND_DEST/main" "$BACKEND_DEST/main.spec"
mkdir -p "$APP_CONTENTS/Frameworks/JarvisSpeech"
rsync -a --delete "$ROOT_DIR/.build/speech-runtime/" "$APP_CONTENTS/Frameworks/JarvisSpeech/"
mkdir -p "$APP_RESOURCES/punctuation-model"
rsync -a --delete "$ROOT_DIR/.build/punctuation-model/" "$APP_RESOURCES/punctuation-model/"
if (( ${#SPEECH_MODELS} )); then
  # Rebuild the folder so removed models (Whisper, SpeedASR) never linger.
  rm -rf "$APP_RESOURCES/speech-models"
  mkdir -p "$APP_RESOURCES/speech-models"
  for speech_model in moonshine fluid; do
    if (( ${SPEECH_MODELS[(Ie)all]} || ${SPEECH_MODELS[(Ie)$speech_model]} )); then
      mkdir -p "$APP_RESOURCES/speech-models/$speech_model"
      rsync -a --delete "$ROOT_DIR/.build/speech-weights/$speech_model/" "$APP_RESOURCES/speech-models/$speech_model/"
    fi
  done
fi
mkdir -p "$APP_RESOURCES/native"
# Older builds staged a speaker model under voice/. Leave it out and drop it from the bundle.
rsync -a --delete --delete-excluded --exclude=/voice/ "$ROOT_DIR/.build/native-runtime/" "$APP_RESOURCES/native/"

# Copy the source-of-truth Info.plist into the bundle (mic usage string
# is what unlocks the macOS permission prompt — never `swift run`).
# Source: Sources/JarvisMacOS/Resources/Info.plist
cp "$ROOT_DIR/Sources/JarvisMacOS/Resources/Info.plist" "$APP_CONTENTS/Info.plist"

# Stamp source identity and verify the bundle contains the binary just built.
BUILD_REVISION="$(git rev-parse --short=12 HEAD)"
if [[ -n "$(git status --porcelain --untracked-files=normal)" ]]; then
  BUILD_REVISION="${BUILD_REVISION}+modified"
fi
BUILD_TIMESTAMP="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
EXECUTABLE_UUID="$(xcrun dwarfdump --uuid "$NEW_BIN" | awk '{print $2; exit}')"
BUNDLE_UUID="$(xcrun dwarfdump --uuid "$APP_MACOS/Jarvis" | awk '{print $2; exit}')"
if [[ -z "$EXECUTABLE_UUID" || "$EXECUTABLE_UUID" != "$BUNDLE_UUID" ]]; then
  echo "Packaged executable does not match the new build." >&2
  exit 1
fi
/usr/libexec/PlistBuddy -c "Add :JarvisBuildRevision string $BUILD_REVISION" "$APP_CONTENTS/Info.plist"
/usr/libexec/PlistBuddy -c "Add :JarvisBuildTimestamp string $BUILD_TIMESTAMP" "$APP_CONTENTS/Info.plist"
/usr/libexec/PlistBuddy -c "Add :JarvisExecutableUUID string $EXECUTABLE_UUID" "$APP_CONTENTS/Info.plist"
echo "[Package] Source $BUILD_REVISION; binary $EXECUTABLE_UUID; built $BUILD_TIMESTAMP"

if [[ -f "$ROOT_DIR/Sources/JarvisMacOS/Resources/AppIcon.icns" ]]; then
  cp "$ROOT_DIR/Sources/JarvisMacOS/Resources/AppIcon.icns" "$APP_RESOURCES/AppIcon.icns"
fi

# Exact approved Three.js orb. Kept separate from the native application UI.
ORB_SOURCE="$ROOT_DIR/Sources/JarvisMacOS/UI/Obsidian/OrbAssets"
[[ -s "$ORB_SOURCE/renderer.html" && -s "$ORB_SOURCE/THREE-LICENSE.txt" ]] || { echo "Orb renderer assets are missing." >&2; exit 1; }
mkdir -p "$APP_RESOURCES/Orb"
rsync -a --delete "$ORB_SOURCE/" "$APP_RESOURCES/Orb/"

# Local command test runner (available only while test mode is enabled).
cp "$ROOT_DIR/scripts/command-test-runner.html" "$APP_RESOURCES/command-test-runner.html"
# Card typefaces (registered via ATSApplicationFontsPath = Fonts).
FONT_SRC="$ROOT_DIR/Sources/JarvisMacOS/Resources/Fonts"
if [[ -d "$FONT_SRC" ]]; then
  rm -rf "$APP_RESOURCES/Fonts"
  cp -R "$FONT_SRC" "$APP_RESOURCES/Fonts"
fi

# Keep release symbols in the build products and dSYM, outside the shipped app.
xcrun strip -x "$APP_MACOS/Jarvis" "$APP_MACOS/JarvisBackend"
xcrun strip -x "$APP_CONTENTS/Frameworks/JarvisSpeech/"*.dylib "$APP_CONTENTS/Frameworks/JarvisSpeech/"Jarvis*

# Re-sign AFTER all bundle contents are in place. macOS kills an app
# whose bundle signature no longer matches its executable ("Killed: 9" at
# launch) — which is exactly what a stale signature produces after a repackage.
#
# ── Signing identity and the Accessibility grant ────────────────────────────
# With an AD-HOC signature (`-`), the TCC (Accessibility) grant is keyed to the
# binary's cdhash — every repackage changes it, so the toggle stays ON in
# System Settings while `AXIsProcessTrusted()` returns false for the new
# build ("paste silently does nothing" after every rebuild). Signing with a
# STABLE identity (any real certificate) yields a designated requirement that
# outlives rebuilds, so the grant survives — the user re-adds the entry ONCE.
# Prefer any available code-signing identity; fall back to ad-hoc.
SIGN_IDENTITY="$(
  security find-identity -v -p codesigning 2>/dev/null \
    | awk -F'"' '/"/ { print $2; exit }'
)"

sign_app() {
  local code
  local -a hardened
  # The hardened runtime stops other programs from loading code into Jarvis and
  # using its Accessibility and microphone access. It needs a real certificate,
  # because every library must come from the same team.
  if [[ -n "$SIGN_IDENTITY" ]]; then hardened=(--options runtime --timestamp=none); fi
  # macOS counts every file in these folders as code, licences and scripts included.
  for code in "$APP_CONTENTS/Frameworks/JarvisSpeech/"*(.) "$APP_RESOURCES/native/"*.dylib "$APP_MACOS/"*(.); do
    [[ "$code" == "$APP_MACOS/Jarvis" ]] && continue
    codesign --force --sign "${SIGN_IDENTITY:--}" $hardened "$code"
  done
  if [[ -n "$SIGN_IDENTITY" ]] && codesign --force --sign "$SIGN_IDENTITY" $hardened \
      --entitlements "$ROOT_DIR/Sources/JarvisMacOS/JarvisMacOS.entitlements" "$APP_BUNDLE"; then
    echo "[Package] Signed $APP_BUNDLE with '$SIGN_IDENTITY' (stable — AX grant survives rebuilds)"
  else
    codesign --force --deep --sign - "$APP_BUNDLE" >/dev/null 2>&1 \
      && echo "[Package][WARN] Signed ad-hoc — the Accessibility grant will NOT survive rebuilds (re-add Jarvis in Privacy & Security → Accessibility after each package)" \
      || echo "[Package][WARN] codesign failed — app launch may be killed by Gatekeeper"
  fi
}
python3 "$ROOT_DIR/scripts/check_private_artifacts.py" --bundle "$APP_BUNDLE"
sign_app

if (( ! REFRESH_FRONTEND )); then
  if [[ -f "$BACKEND_DEST/.env" || -f "$BACKEND_DEST/embeddings.npy" ]]; then
    rm -f "$BACKEND_DEST/.env" "$BACKEND_DEST/embeddings.npy"
    sign_app
  fi
fi

codesign --verify --deep "$APP_BUNDLE"
if (( INSTALL_APP )); then
  # Never replace executable pages under a running process. Quit normally so
  # state and the clean-exit marker are saved before copying the new bundle.
  if pgrep -x Jarvis >/dev/null; then
    # By path: the bundle id can also match the copy that was just built.
    osascript -e 'tell application "/Applications/Jarvis.app" to quit'
    for attempt in {1..50}; do
      if ! pgrep -x Jarvis >/dev/null; then break; fi
      sleep 0.1
    done
    if pgrep -x Jarvis >/dev/null; then
      echo "Jarvis is still running. Quit it before installing." >&2
      exit 1
    fi
  fi
  # An unsigned build over a signed one would silently lose the granted permissions.
  if codesign -dvv /Applications/Jarvis.app 2>&1 | grep -q '^Authority=' && ! codesign -dvv "$APP_BUNDLE" 2>&1 | grep -q '^Authority='; then
    echo "Not installed: this build has no certificate, so macOS would drop Jarvis's permissions. Unlock the login keychain and try again." >&2
    exit 1
  fi
  # Copy first, so a full disk never leaves this Mac without the app.
  rm -rf /Applications/.Jarvis.new.app
  ditto "$APP_BUNDLE" /Applications/.Jarvis.new.app
  # Replace, never merge: ditto onto an existing bundle keeps files that were
  # removed from the build (old speech models) and breaks the signature seal.
  rm -rf /Applications/Jarvis.app
  mv /Applications/.Jarvis.new.app /Applications/Jarvis.app
  codesign --verify --deep /Applications/Jarvis.app
  INSTALLED_UUID="$(xcrun dwarfdump --uuid /Applications/Jarvis.app/Contents/MacOS/Jarvis | awk '{print $2; exit}')"
  if [[ "$INSTALLED_UUID" != "$EXECUTABLE_UUID" ]]; then
    echo "Installed executable does not match the verified build." >&2
    exit 1
  fi
  APP_BUNDLE=/Applications/Jarvis.app
  echo "[Package] Installed and verified $INSTALLED_UUID in /Applications"
fi
echo "Packaged app bundle: $APP_BUNDLE"
if (( OPEN_APP )); then open "$APP_BUNDLE"; fi
