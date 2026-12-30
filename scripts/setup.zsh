#!/bin/zsh
# Read-only preflight, followed by the same release build used by developers.
set -eu
cd "${0:A:h:h}"
if (( $# > 1 )) || [[ ${1:-} != (''|--check) ]]; then
  print -u2 'Usage: ./scripts/setup.zsh [--check]'
  exit 2
fi
typeset -a packages
typeset -i blockers
autoload -Uz is-at-least
# Finder and newly opened terminals may not have picked up Homebrew yet.
path+=(/opt/homebrew/bin)
export PATH

problem() {
  print -r -- "• $1"
  (( ++blockers ))
}
dependency() {
  packages+=("$1")
  print -r -- "• $2  Run: brew install $1"
}
confirm() {
  local reply=''
  print -n -r -- "$1 [y/N] "
  read -r reply && [[ ${reply:l} == (y|yes) ]]
}

check_build() {
  packages=()
  blockers=0
  local os sdk developer rust free candidate
  print 'Checking this Mac for Jarvis…'
  os=$(sw_vers -productVersion 2>/dev/null || true)
  if [[ $(uname -s) != Darwin ]] || ! is-at-least 26 "${os:-0}"; then
    problem 'Use a Mac running macOS 26 or newer. Check System Settings → General → Software Update.'
  fi
  if [[ $(uname -m) != arm64 ]]; then
    problem 'Use an Apple silicon Mac. On one already? In Finder, select Terminal → Get Info and turn off Open using Rosetta, then reopen Terminal.'
  fi
  developer=${DEVELOPER_DIR:-$(xcode-select -p 2>/dev/null || true)}
  if [[ -n "$developer" && "$developer" != */CommandLineTools ]] && xcodebuild -version >/dev/null 2>&1; then
    sdk=$(xcrun --sdk macosx --show-sdk-version 2>/dev/null || true)
  else
    sdk=''
  fi
  if ! is-at-least 26 "${sdk:-0}" || ! xcrun --sdk macosx --find swiftc >/dev/null 2>&1 ||
     ! xcrun --sdk macosx --find clang++ >/dev/null 2>&1 || ! xcodebuild -checkFirstLaunchStatus >/dev/null 2>&1; then
    problem 'Install Xcode 26 or newer from the App Store, open it and finish setup. In Xcode → Settings → Locations, select it under Command Line Tools. The macOS 26 SDK or newer is required.'
  fi
  rust=$(rustc --version 2>/dev/null | awk '{print $2}')
  if ! is-at-least 1.92 "${rust:-0}" || ! cargo --version >/dev/null 2>&1; then
    dependency rust 'Install Rust 1.92 or newer with Cargo. If you use rustup, run rustup update stable and select stable.'
  fi
  if ! cmake --version >/dev/null 2>&1; then dependency cmake 'CMake is missing.'; fi
  # Keep the interpreter in sync with prepare_native_runtime.zsh. Probe without writing bytecode.
  export JARVIS_SETUP_PYTHON=''
  for candidate in /opt/homebrew/bin/python3.11 /usr/local/bin/python3.11 "${commands[python3]:-}" /opt/homebrew/bin/python3; do
    [[ -x "$candidate" ]] || continue
    if "$candidate" -IB -c 'import sys, venv, ensurepip; sys.exit(sys.version_info < (3,11))' 2>/dev/null; then
      export JARVIS_SETUP_PYTHON="$candidate"
      break
    fi
  done
  if [[ -z "$JARVIS_SETUP_PYTHON" ]]; then dependency python@3.11 'Install Python 3.11 or newer with venv.'; fi
  free=$(df -Pk . | awk 'NR==2 {print $4}')
  if [[ "$free" != <-> ]] || (( free < 12 * 1024 * 1024 )); then
    problem 'Make at least 12 GB available on the volume holding this checkout. See System Settings → General → Storage.'
  fi
  if [[ ! -w /Applications ]]; then problem 'Use a Mac account that can install apps in /Applications.'; fi
  if [[ -e /Applications/Jarvis.app && $(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' /Applications/Jarvis.app/Contents/Info.plist 2>/dev/null || true) != local.jarvis.macos ]]; then
    problem 'Another app already uses /Applications/Jarvis.app. Move it aside in Finder before installing.'
  fi
  if (( ${#packages} )) && ! command -v brew >/dev/null; then
    problem 'For the brew commands above, install the macOS .pkg from https://github.com/Homebrew/brew/releases/latest and reopen Terminal. You can also install those tools yourself.'
  fi
  if (( ! blockers && ! ${#packages} )); then print 'All build requirements are ready.'; fi
}

has_identity() {
  security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/"/ { found=1 } END { exit !found }'
}
check_build
if ! has_identity; then
  print 'No signing certificate found. An ad-hoc build works, but macOS can forget Accessibility after each rebuild. A free Apple Development certificate can keep access between builds.'
fi
if [[ ${1:-} == --check ]]; then
  exit $(( blockers || ${#packages} > 0 ))
fi
if (( ${#packages} )) && command -v brew >/dev/null; then
  if confirm "Install the missing tools with brew install ${packages[*]}?"; then
    brew install "${packages[@]}"
    rehash
    check_build
  fi
fi
if (( blockers || ${#packages} )); then
  print -u2 'Fix the items above, then run ./scripts/setup.zsh again.'
  exit 1
fi
if ! has_identity && confirm 'Pause for you to create a stable signing certificate in Xcode?'; then
  print 'Open Xcode → Settings → Accounts and add your Apple Account. Select your Personal Team → Manage Certificates → + → Apple Development. No paid membership is needed.'
  print 'Press Return when ready to check again.'
  read -r || exit 1
  if ! has_identity; then
    print 'No valid certificate found yet. Run setup again when it appears, or decline the pause for an ad-hoc build.'
    exit 1
  fi
fi
print 'Building Jarvis. The first build downloads dependencies and may take several minutes.'
print 'When ready, the installer quits any running Jarvis, replaces /Applications/Jarvis.app and opens it.'
exec ./scripts/package_jarvis_app.zsh --install
