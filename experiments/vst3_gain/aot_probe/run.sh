#!/usr/bin/env bash
set -euo pipefail
ulimit -c 0

source_dir=$(cd -- "$(dirname -- "$0")" && pwd)
probe_dir=$(mktemp -d)
trap 'rm -rf -- "$probe_dir"' EXIT
cp "$source_dir"/thread_probe.{dart,rs} "$probe_dir/"
cd -- "$probe_dir"

dart=${DART:-dart}
"$dart" --version
rustc --edition 2024 --crate-type cdylib thread_probe.rs -o libthread_probe.dylib
"$dart" compile exe thread_probe.dart -o thread_probe
"$dart" compile aot-snapshot thread_probe.dart -o thread_probe.aot
file thread_probe thread_probe.aot libthread_probe.dylib
nm -gU thread_probe.aot

expect_abort() {
  local message=$1
  shift
  local status=0
  { "$@"; } > probe.log 2>&1 || status=$?
  if [[ $status != 134 ]] || ! grep -Fm 1 "$message" probe.log; then
    cat probe.log >&2
    printf 'Expected SIGABRT (134) containing "%s", got status %s\n' "$message" "$status" >&2
    return 1
  fi
}

env -u DART_VM_OPTIONS ./thread_probe local same
expect_abort 'Cannot invoke native callback outside an isolate' \
  env -u DART_VM_OPTIONS ./thread_probe local foreign
expect_abort 'Pass --experimental-shared-data' \
  env -u DART_VM_OPTIONS ./thread_probe group foreign
expect_abort 'available for experimentation in dev or main' \
  env DART_VM_OPTIONS=--experimental-shared-data ./thread_probe group foreign
