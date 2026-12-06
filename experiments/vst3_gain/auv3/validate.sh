#!/usr/bin/env bash
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
output="$(cd "$here/../../.." && pwd)/build/vst3_gain/formats"
build_dir="${HUM_AUV3_BUILD_DIR:-$output/auv3-build}"
app="$build_dir/Release/HumGainAUv3.app"
appex="$app/Contents/PlugIns/HumGain.appex"
lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
if [[ ! -d "$appex" ]]; then
  echo 'Build the AUv3 app with experiments/vst3_gain/auv3/build.sh.' >&2
  exit 1
fi

unregister() {
  pluginkit -r "$appex" >/dev/null 2>&1 || true
  "$lsregister" -u "$app" >/dev/null 2>&1 || true
}
trap unregister EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
"$lsregister" -f -R "$app"
pluginkit -a "$appex"

log="$build_dir/auval.log"
for attempt in {1..10}; do
  if auval -s aufx | grep -F 'aufx HgA3 Hume' >/dev/null; then
    break
  fi
  sleep 1
done
auval -v aufx HgA3 Hume -oop | tee "$log"
grep -F 'Loaded AudioUnit out-of-process: true' "$log" >/dev/null
grep -F 'AU VALIDATION SUCCEEDED' "$log" >/dev/null

if (( $# )); then
  "$@"
fi
