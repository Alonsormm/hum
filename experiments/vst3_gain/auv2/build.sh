#!/usr/bin/env bash
set -euo pipefail

if [[ "$(uname -s)/$(uname -m)" != Darwin/arm64 ]]; then
  echo "Build the AUv2 experiment on Apple Silicon macOS." >&2
  exit 1
fi

here="$(cd "$(dirname "$0")" && pwd)"
output="$(cd "$here/../../.." && pwd)/build/vst3_gain/formats"
clap="${1:-$output/HumGain.clap}"
if [[ ! -d "$clap" ]]; then
  echo "Build HumGain.clap first with experiments/vst3_gain/clap/run.sh --build-only." >&2
  exit 1
fi
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

if command -v cmake >/dev/null; then
  cmake_cmd=(cmake)
else
  cmake_cmd=(uvx --from cmake==4.1.2 cmake)
fi

fetch() {
  local destination="$1" remote="$2" tag="$3" commit="$4"
  if [[ ! -d "$destination/.git" ]]; then
    git -c advice.detachedHead=false clone --depth 1 --branch "$tag" "$remote" "$destination"
  fi
  if [[ "$(git -C "$destination" rev-parse HEAD)" != "$commit" ]]; then
    echo "Unexpected source revision in $destination (expected $commit)." >&2
    exit 1
  fi
}

deps="$output/deps"
mkdir -p "$deps"
fetch "$deps/clap-wrapper-v0.18.0" https://github.com/free-audio/clap-wrapper.git v0.18.0 c3a2531a5e66572b4246fc64271e2103d0de37bb
fetch "$deps/clap-1.2.10" https://github.com/free-audio/clap.git 1.2.10 195b42a004144fab0b3cf95e9c067187d15365b7
fetch "$deps/AudioUnitSDK-1.1.0" https://github.com/apple/AudioUnitSDK.git AudioUnitSDK-1.1.0 53a9a2008aae7fb1b0a9f093dd523b9b12f6c0d9

work="$output/auv2-build"
"${cmake_cmd[@]}" -S "$here" -B "$work" -G 'Unix Makefiles' \
  -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 \
  -DCLAP_WRAPPER_SOURCE="$deps/clap-wrapper-v0.18.0" \
  -DCLAP_SDK_ROOT="$deps/clap-1.2.10" -DAUDIOUNIT_SDK_ROOT="$deps/AudioUnitSDK-1.1.0"
"${cmake_cmd[@]}" --build "$work" --parallel "$(sysctl -n hw.ncpu)" --target HumGainAUv2

component="${HUM_AUV2_BUNDLE:-$output/HumGainAUv2.component}"
embedded="$component/Contents/PlugIns/HumGainAUv2.clap"
mkdir -p "$(dirname "$component")"
ditto "$work/HumGainAUv2.component" "$component"
# CMake's configure step can overwrite the bundle Info.plist on an incremental
# build without relinking. Copy the wrapper-generated AudioComponents metadata.
install -m 644 "$work/HumGainAUv2-build-helper-output/auv2_Info.plist" "$component/Contents/Info.plist"
plutil -remove AudioComponents.0.resourceUsage "$component/Contents/Info.plist"
ditto "$clap" "$embedded"
codesign --verify --deep --strict "$embedded"
codesign --force --sign - "$component"
codesign --verify --deep --strict "$component"
file "$component/Contents/MacOS/HumGainAUv2"
printf 'Built %s\n' "$component"
