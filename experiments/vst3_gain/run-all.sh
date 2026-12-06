#!/usr/bin/env bash
set -euo pipefail

if [[ "$(uname -s)/$(uname -m)" != Darwin/arm64 ]]; then
  echo 'Build the Hum plug-in experiment on Apple Silicon macOS.' >&2
  exit 1
fi

experiment="$(cd "$(dirname "$0")" && pwd)"
cd "$experiment/../.."
output="$PWD/build/vst3_gain/formats"
mkdir -p "$output"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

if [[ -z "${VST3_SDK_DIR:-}" ]]; then
  VST3_SDK_DIR="$PWD/build/vst3sdk"
  if [[ ! -e "$VST3_SDK_DIR" ]]; then
    git -c advice.detachedHead=false clone --branch v3.8.1_build_84 --depth 1 --recurse-submodules \
      https://github.com/steinbergmedia/vst3sdk.git "$VST3_SDK_DIR"
  fi
fi
export VST3_SDK_DIR

"$experiment/run.sh" --rust 2>&1 | tee "$output/vst3.log"
ditto "$PWD/build/vst3_gain/VST3/Release/HumGainRust.vst3" "$output/HumGainRust.vst3"
codesign --verify --deep --strict "$output/HumGainRust.vst3"
"$experiment/clap/run.sh" 2>&1 | tee "$output/clap.log"

xcrun clang++ -std=c++17 -fobjc-arc -Wall -Wextra -Wpedantic -arch arm64 -O2 \
  -mmacosx-version-min=14.0 "$experiment/au/verify.mm" \
  -framework AVFoundation -framework AudioToolbox -o "$output/verify_au"

"$experiment/auv2/build.sh" 2>&1 | tee "$output/auv2-build.log"
"$experiment/auv2/validate.sh" "$output/verify_au" HgV2 HuMx --in-process \
  2>&1 | tee "$output/auv2.log"

"$experiment/auv3/build.sh" 2>&1 | tee "$output/auv3-build.log"
"$experiment/auv3/validate.sh" "$output/verify_au" HgA3 Hume --out-of-process \
  2>&1 | tee "$output/auv3.log"

stateful="$output/clap-stateful"
export HUM_AUV2_BUNDLE="$output/auv2-stateful/HumGainAUv2.component"
export HUM_AUV3_BUILD_DIR="$output/auv3-stateful-build"
"$experiment/auv2/build.sh" "$stateful/HumGain.clap" 2>&1 | tee "$output/auv2-stateful-build.log"
"$experiment/auv2/validate.sh" "$output/verify_au" HgV2 HuMx --in-process --fixture "$stateful/fixture.bin" \
  2>&1 | tee "$output/auv2-stateful.log"
"$experiment/auv3/build.sh" "$stateful/HumGain.clap" 2>&1 | tee "$output/auv3-stateful-build.log"
"$experiment/auv3/validate.sh" "$output/verify_au" HgA3 Hume --out-of-process --fixture "$stateful/fixture.bin" \
  2>&1 | tee "$output/auv3-stateful.log"
