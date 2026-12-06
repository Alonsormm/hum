#!/usr/bin/env bash
set -euo pipefail

probe="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$probe/../../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT

if [[ "$(uname -s)/$(uname -m)" != Darwin/arm64 ]]; then
  echo 'This probe requires macOS on Apple Silicon.' >&2
  exit 2
fi

export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
flutter_sdk="${FLUTTER_SDK:-${FVM_CACHE_PATH:-$HOME/fvm/versions}/3.50.1}"
flutter="$flutter_sdk/bin/flutter"
"$flutter" create --platforms macos --project-name hum_embed_probe --no-pub "$work"
cp "$probe/main.dart" "$work/lib/main.dart"
cat > "$work/pubspec.yaml" <<EOF_PUBSPEC
name: hum_embed_probe
description: Headless Hum AOT experiment.
publish_to: none
version: 0.0.1+1
environment:
  sdk: ^3.14.0
dependencies:
  flutter:
    sdk: flutter
  hum:
    path: "$repo/packages/hum"
EOF_PUBSPEC

cd "$work"
"$flutter" build macos --release

frameworks="$work/build/macos/Build/Products/Release/hum_embed_probe.app/Contents/Frameworks"
headers="$flutter_sdk/bin/cache/artifacts/engine/darwin-x64-release/FlutterMacOS.xcframework/macos-arm64_x86_64"
"${RUSTC:-rustc}" --edition 2024 --target aarch64-apple-darwin --crate-type staticlib \
  "$probe/audio.rs" -o libprobe_audio.a
xcrun clang++ -std=c++17 -fobjc-arc -arch arm64 -F "$headers" \
  "$probe/host.mm" libprobe_audio.a -framework FlutterMacOS -framework Cocoa \
  -Wl,-rpath,"$frameworks" -Wl,-u,_probe_take_block -Wl,-u,_probe_submit_output \
  -Wl,-export_dynamic -o headless_host
./headless_host "$frameworks/App.framework"
