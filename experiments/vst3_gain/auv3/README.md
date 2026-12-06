# Hum Gain macOS AUv3

The Xcode build uses clap-wrapper to package the Rust CLAP and its Dart AOT
worker in a sandboxed Audio Unit extension. It produces a containing app for
registration with macOS. The containing app is
`build/vst3_gain/formats/auv3-build/Release/HumGainAUv3.app`.

## Build and test

Run from the repository root on Apple Silicon with Xcode and CMake 3.25 or
later (or `uvx`). The [AUv2 build](../auv2/build.sh) prepares the same pinned
wrapper and CLAP SDK checkouts. If building only AUv3, use these commands to
prepare the dependencies and the signed CLAP.

```sh
./experiments/vst3_gain/clap/run.sh --build-only
deps=build/vst3_gain/formats/deps
mkdir -p "$deps"
git clone --depth 1 --branch v0.18.0 https://github.com/free-audio/clap-wrapper.git "$deps/clap-wrapper-v0.18.0"
git clone --depth 1 --branch 1.2.10 https://github.com/free-audio/clap.git "$deps/clap-1.2.10"
```

Build and validate the extension out of process.

```sh
./experiments/vst3_gain/auv3/build.sh
./experiments/vst3_gain/auv3/validate.sh
```

The build uses ad-hoc signing. Xcode registers the containing app, and the
validation script also registers its exact extension before invoking
`auval -v aufx HgA3 Hume -oop`. The validation script unregisters that app and
extension on exit. Pass a numerical verifier command to run it while the
extension is registered. The validation log is
`build/vst3_gain/formats/auv3-build/auval.log`.

## Stateful rendering

The build applies [reset.patch](reset.patch) to an archive of the pinned
clap-wrapper checkout. The patch forwards Core Audio reset to CLAP and
invalidates cached render-cycle output. A fresh render after reset then
starts with fresh Hum graph state and the original 64-sample latency.

To test a second CLAP bundle separately, set `HUM_AUV3_BUILD_DIR` to an
alternate build directory for both scripts and pass the bundle path to
`build.sh`. Validate these builds sequentially because they register the
same Audio Unit identifiers.
