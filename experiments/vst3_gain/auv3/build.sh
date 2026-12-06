#!/usr/bin/env bash
set -euo pipefail

if [[ "$(uname -m)" != arm64 || "$(uname -s)" != Darwin ]]; then
  echo 'Run the AUv3 experiment on Apple Silicon macOS.' >&2
  exit 1
fi

experiment="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$experiment/../../.." && pwd)"
formats="$repo/build/vst3_gain/formats"
clap_bundle="${1:-$formats/HumGain.clap}"
wrapper="${CLAP_WRAPPER_DIR:-$formats/deps/clap-wrapper-v0.18.0}"
clap_sdk="${CLAP_SDK_ROOT:-$formats/deps/clap-1.2.10}"
output="${HUM_AUV3_BUILD_DIR:-$formats/auv3-build}"
app="$output/Release/HumGainAUv3.app"
appex="$app/Contents/PlugIns/HumGain.appex"

if [[ ! -x "$clap_bundle/Contents/MacOS/hum_gain_worker" ]]; then
  echo 'Build HumGain.clap first with experiments/vst3_gain/clap/run.sh --build-only.' >&2
  exit 1
fi

check_revision() {
  local checkout="$1" commit="$2"
  if [[ ! -d "$checkout/.git" || "$(git -C "$checkout" rev-parse HEAD)" != "$commit" ]]; then
    echo "Expected revision $commit in $checkout. See auv3/README.md." >&2
    exit 1
  fi
}

check_revision "$wrapper" c3a2531a5e66572b4246fc64271e2103d0de37bb
check_revision "$clap_sdk" 195b42a004144fab0b3cf95e9c067187d15365b7
codesign --verify --deep --strict "$clap_bundle"

# Build the patched source tree without mutating the shared pinned checkout.
overlay="$output/wrapper-source"
mkdir -p "$overlay"
git -C "$wrapper" archive HEAD | tar -xf - -C "$overlay"
patch -s -F 0 -d "$overlay" -p1 < "$experiment/reset.patch"
overlay="$(cd "$overlay" && pwd)"

export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
if command -v cmake >/dev/null; then
  cmake_cmd=(cmake)
else
  cmake_cmd=(uvx --from cmake==4.1.2 cmake)
fi

"${cmake_cmd[@]}" -S "$experiment" -B "$output" -G Xcode \
  -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 \
  -DCMAKE_XCODE_ATTRIBUTE_CODE_SIGN_IDENTITY=- \
  -DCLAP_WRAPPER_DIR="$overlay" \
  -DCLAP_WRAPPER_CMAKE_CURRENT_SOURCE_DIR="$overlay" \
  -DCLAP_SDK_ROOT="$(cd "$clap_sdk" && pwd)" \
  -DHUM_CLAP_BUNDLE="$(cd "$clap_bundle" && pwd)"
"${cmake_cmd[@]}" --build "$output" --config Release --target gain_app
codesign --verify --deep --strict "$app"
file "$appex/Contents/MacOS/HumGain"
printf 'Built %s\n' "$app"
