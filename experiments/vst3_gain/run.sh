#!/usr/bin/env bash
set -euo pipefail

if [[ "$(uname -m)" != arm64 || "$(uname -s)" != Darwin ]]; then
  echo 'Run the experiment on Apple Silicon macOS.' >&2
  exit 1
fi

case "${1:-}" in
  '') targets=(HumGain verify_gain validator); name=HumGain; checks=--strict ;;
  --rust) targets=(verify_gain validator); name=HumGainRust; checks=--portable ;;
  *) echo "Usage: $0 [--rust]" >&2; exit 2 ;;
esac

: "${VST3_SDK_DIR:?Set VST3_SDK_DIR to the Steinberg SDK checkout (see README.md)}"
if [[ ! -d "$VST3_SDK_DIR" ]]; then
  echo "VST3_SDK_DIR does not exist: $VST3_SDK_DIR" >&2
  exit 1
fi
vst3_sdk_dir="$(cd "$VST3_SDK_DIR" && pwd)"

experiment="$(cd "$(dirname "$0")" && pwd)"
cd "$experiment/../.."

export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
flutter_sdk="${FLUTTER_SDK:-${FVM_CACHE_PATH:-$HOME/fvm/versions}/3.50.1}"
if [[ ! -x "$flutter_sdk/bin/flutter" || ! -x "$flutter_sdk/bin/dart" ]]; then
  echo "Flutter/Dart SDK not found at $flutter_sdk (set FLUTTER_SDK or install via FVM)." >&2
  exit 1
fi

output="$PWD/build/vst3_gain"
bundle="$output/VST3/Release/$name.vst3"
if command -v cmake >/dev/null; then
  cmake_cmd=(cmake)
elif command -v uvx >/dev/null; then
  cmake_cmd=(uvx --from cmake==4.1.2 cmake)
else
  echo 'Neither cmake nor uvx was found on PATH.' >&2
  exit 1
fi

jobs="$(sysctl -n hw.ncpu)"
mkdir -p "$output"
"$flutter_sdk/bin/flutter" pub get --enforce-lockfile
"$flutter_sdk/bin/dart" compile exe "$experiment/worker.dart" -o "$output/hum_gain_worker"
"${cmake_cmd[@]}" -S "$experiment" -B "$output" -G 'Unix Makefiles' \
  -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DCMAKE_OSX_DEPLOYMENT_TARGET=12.0 -DVST3_SDK_DIR="$vst3_sdk_dir"
"${cmake_cmd[@]}" --build "$output" --parallel "$jobs" --target "${targets[@]}"
if [[ "$name" == HumGainRust ]]; then
  if command -v mise >/dev/null; then
    cargo_cmd=(mise exec rust@1.100.0 -- cargo)
  else
    cargo_cmd=(cargo)
  fi
  CARGO_TARGET_DIR="$output/rust-target" MACOSX_DEPLOYMENT_TARGET=14.0 \
    "${cargo_cmd[@]}" build --release --locked --target aarch64-apple-darwin \
    --manifest-path "$experiment/rust/Cargo.toml"
  mkdir -p "$bundle/Contents/MacOS"
  install -m 644 "$experiment/rust/Info.plist" "$bundle/Contents/Info.plist"
  install -m 755 "$output/rust-target/aarch64-apple-darwin/release/libhum_gain_rust.dylib" \
    "$bundle/Contents/MacOS/$name"
fi
install_worker() {
  local worker="$1" plugin="$2"
  install -m 755 "$worker" "$plugin/Contents/MacOS/hum_gain_worker"
  codesign --force --sign - "$plugin/Contents/MacOS/hum_gain_worker"
  codesign --force --sign - "$plugin"
  codesign --verify --deep --strict "$plugin"
}

install_worker "$output/hum_gain_worker" "$bundle"
file "$bundle/Contents/MacOS/$name" "$bundle/Contents/MacOS/hum_gain_worker"
"$output/bin/Release/validator" "$bundle"
"$output/bin/Release/verify_gain" "$bundle" "$checks"

if [[ "$name" == HumGainRust ]]; then
  # Keep the gain bundle intact while running a separate graph in the same wrapper.
  stateful="$output/stateful"
  mkdir -p "$stateful"
  "$flutter_sdk/bin/dart" compile exe "$experiment/stateful_probe.dart" -o "$stateful/worker"
  "$stateful/worker" --fixture "$stateful/fixture.bin"
  ditto "$bundle" "$stateful/$name.vst3"
  install_worker "$stateful/worker" "$stateful/$name.vst3"
  "$output/bin/Release/verify_gain" "$stateful/$name.vst3" --fixture "$stateful/fixture.bin"
fi
