#!/usr/bin/env bash
set -euo pipefail

if [[ "$(uname -s)/$(uname -m)" != Darwin/arm64 ]]; then
  echo 'Run the CLAP experiment on Apple Silicon macOS.' >&2
  exit 1
fi
if [[ $# -gt 1 || ( $# -eq 1 && "$1" != --build-only ) ]]; then
  echo "Usage: $0 [--build-only]" >&2
  exit 2
fi

clap="$(cd "$(dirname "$0")" && pwd)"
experiment="$(cd "$clap/.." && pwd)"
cd "$experiment/../.."

export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
flutter_sdk="${FLUTTER_SDK:-${FVM_CACHE_PATH:-$HOME/fvm/versions}/3.50.1}"
if [[ ! -x "$flutter_sdk/bin/flutter" || ! -x "$flutter_sdk/bin/dart" ]]; then
  echo "Flutter 3.50.1 not found at $flutter_sdk (set FLUTTER_SDK or install via FVM)." >&2
  exit 1
fi
if command -v mise >/dev/null; then
  cargo_cmd=(mise exec rust@1.100.0 -- cargo)
else
  cargo_cmd=(cargo)
fi

output="$PWD/build/vst3_gain/formats"
target="$PWD/build/vst3_gain/rust-target"
bundle="$output/HumGain.clap"
mkdir -p "$bundle/Contents/MacOS"
"$flutter_sdk/bin/flutter" pub get --enforce-lockfile
CARGO_TARGET_DIR="$target" MACOSX_DEPLOYMENT_TARGET=14.0 \
  "${cargo_cmd[@]}" build --release --locked --target aarch64-apple-darwin \
  --manifest-path "$experiment/rust/Cargo.toml"
"$flutter_sdk/bin/dart" compile exe "$experiment/worker.dart" -o "$output/hum_gain_worker"
install -m 755 "$target/aarch64-apple-darwin/release/libhum_gain_rust.dylib" "$bundle/Contents/MacOS/HumGain"
install -m 644 "$experiment/rust/Info.plist" "$bundle/Contents/Info.plist"
plutil -replace CFBundleExecutable -string HumGain "$bundle/Contents/Info.plist"
plutil -replace CFBundleName -string HumGain "$bundle/Contents/Info.plist"
plutil -replace CFBundleIdentifier -string org.hum-audio.experiments.gain-clap "$bundle/Contents/Info.plist"

install_worker() {
  local worker="$1" plugin="$2"
  install -m 755 "$worker" "$plugin/Contents/MacOS/hum_gain_worker"
  codesign --force --sign - "$plugin/Contents/MacOS/hum_gain_worker"
  codesign --force --sign - "$plugin"
  codesign --verify --deep --strict "$plugin"
}

install_worker "$output/hum_gain_worker" "$bundle"
file "$bundle/Contents/MacOS/"{HumGain,hum_gain_worker}
if [[ ${1:-} == --build-only ]]; then
  exit 0
fi

sdk="${CLAP_SDK_DIR:-$output/deps/clap-1.2.10}"
if [[ ! -f "$sdk/include/clap/clap.h" && -z "${CLAP_SDK_DIR:-}" ]]; then
  mkdir -p "$output/deps"
  git -c advice.detachedHead=false clone --depth 1 --branch 1.2.10 \
    https://github.com/free-audio/clap.git "$sdk"
fi
if [[ -z "${CLAP_SDK_DIR:-}" && "$(git -C "$sdk" rev-parse HEAD)" != 195b42a004144fab0b3cf95e9c067187d15365b7 ]]; then
  echo 'The bundled test requires the pinned CLAP 1.2.10 headers.' >&2
  exit 1
fi
xcrun clang -std=c17 -Wall -Wextra -Werror -arch arm64 -mmacosx-version-min=14.0 \
  -I"$sdk/include" "$clap/verify.c" -o "$output/verify_clap"
"$output/verify_clap" "$bundle"

stateful="$output/clap-stateful"
mkdir -p "$stateful"
"$flutter_sdk/bin/dart" compile exe "$experiment/stateful_probe.dart" -o "$stateful/worker"
"$stateful/worker" --fixture "$stateful/fixture.bin"
ditto "$bundle" "$stateful/HumGain.clap"
install_worker "$stateful/worker" "$stateful/HumGain.clap"
"$output/verify_clap" "$stateful/HumGain.clap" "$stateful/fixture.bin"
