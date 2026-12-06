#!/usr/bin/env bash
set -euo pipefail

experiment="$(cd "$(dirname "$0")" && pwd)"
cd "$experiment/../.."

: "${VST3_SDK_DIR:?Set VST3_SDK_DIR to the Steinberg SDK checkout (see README.md)}"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
flutter_sdk="${FLUTTER_SDK:-${FVM_CACHE_PATH:-$HOME/fvm/versions}/3.50.1}"
output="$PWD/build/vst3_gain"
bundle="$output/VST3/Release/HumGain.vst3"
if command -v cmake >/dev/null; then
  cmake_cmd=(cmake)
else
  cmake_cmd=(uvx --from cmake==4.1.2 cmake)
fi

if [[ "$(uname -m)" != arm64 || "$(uname -s)" != Darwin ]]; then
  echo 'Run the experiment on Apple Silicon macOS.' >&2
  exit 1
fi

mkdir -p "$output"
"$flutter_sdk/bin/flutter" pub get --enforce-lockfile
"$flutter_sdk/bin/dart" compile exe "$experiment/worker.dart" -o "$output/hum_gain_worker"
"${cmake_cmd[@]}" -S "$experiment" -B "$output" -G 'Unix Makefiles' \
  -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DCMAKE_OSX_DEPLOYMENT_TARGET=12.0 -DVST3_SDK_DIR="$VST3_SDK_DIR"
"${cmake_cmd[@]}" --build "$output" --parallel 4 --target HumGain verify_gain validator
cp "$output/hum_gain_worker" "$bundle/Contents/MacOS/hum_gain_worker"
codesign --force --sign - "$bundle/Contents/MacOS/hum_gain_worker"
codesign --force --sign - "$bundle"
codesign --verify --deep --strict "$bundle"
file "$bundle/Contents/MacOS/"{HumGain,hum_gain_worker}
"$output/bin/Release/validator" "$bundle"
"$output/bin/Release/verify_gain" "$bundle"
