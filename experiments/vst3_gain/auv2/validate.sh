#!/usr/bin/env bash
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
output="$(cd "$here/../../.." && pwd)/build/vst3_gain/formats"
component="${HUM_AUV2_BUNDLE:-$output/HumGainAUv2.component}"
if [[ ! -d "$component" ]]; then
  echo "Build the AUv2 component with experiments/vst3_gain/auv2/build.sh." >&2
  exit 1
fi
plutil -extract AudioComponents xml1 -o /dev/null "$component/Contents/Info.plist"

components="$HOME/Library/Audio/Plug-Ins/Components"
mkdir -p "$components"
stage="$(mktemp -d "$components/.HumGainAUv2-XXXXXX")"
stage_name="${stage##*/}"
registered="$components/${stage_name#.}.component"
unregister() {
  rm -rf -- "$stage" "$registered"
}
trap unregister EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
ditto "$component" "$stage"
mv "$stage" "$registered"

log="$output/auv2-auval.log"
registration_visible() {
  auval -al | awk -v bundle="${registered##*/}" '
    $1 == "aufx" && $2 == "HgV2" && $3 == "HuMx" && index($0, "/" bundle "/") { found = 1 }
    END { exit !found }
  '
}
refresh_registrar() {
  # The user registrar can keep an old directory snapshot until relaunched.
  registrar="$(ps -axo pid=,uid=,command= | awk -v user="$(id -u)" '
    $2 == user && $3 == "/System/Library/Frameworks/AudioToolbox.framework/AudioComponentRegistrar" && NF == 3 {
      print $1
      exit
    }
  ')"
  if [[ -n "$registrar" ]]; then
    kill -KILL "$registrar"
  fi
}
for attempt in {1..10}; do
  if registration_visible; then
    break
  fi
  if [[ "$attempt" == 3 && ${HUM_AUV2_REFRESH_REGISTRAR:-0} == 1 ]]; then
    refresh_registrar
  fi
  sleep 1
done
if ! registration_visible; then
  echo "CoreAudio did not register the test component at $registered." >&2
  echo "To refresh a stale registry, retry with HUM_AUV2_REFRESH_REGISTRAR=1." >&2
  exit 1
fi
auval -v aufx HgV2 HuMx | tee "$log"
grep -F 'AU VALIDATION SUCCEEDED' "$log" >/dev/null

if (( $# )); then
  "$@"
fi
