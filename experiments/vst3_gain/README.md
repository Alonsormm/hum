# Hum Gain VST3 experiment

macOS ARM64 VST3 stereo Float32 fixed-gain (`0.5`) prototype running Hum's `In.stereo`, `Mult.stereo`, and `SyncAudioHost` in a bundled Dart AOT worker.

## Run

Requires Xcode, Git, Flutter 3.50.1 (Dart 3.14.0), and CMake 3.25+ (or `uvx`). Set `FLUTTER_SDK` or `DEVELOPER_DIR` to override defaults.

```sh
fvm install 3.50.1
mkdir -p build
git clone --branch v3.8.1_build_84 --depth 1 --recurse-submodules \
  https://github.com/steinbergmedia/vst3sdk.git build/vst3sdk
VST3_SDK_DIR="$PWD/build/vst3sdk" ./experiments/vst3_gain/run.sh
```

Output bundle: `build/vst3_gain/VST3/Release/HumGain.vst3` (validated with Steinberg `validator` and `verify_gain`).

## Dart AOT / Rust thread probe

Reproduces the `NativeCallable.isolateLocal` / `isolateGroupBound` foreign-thread abort on macOS (requires Rust with edition 2024 and Dart; set `DART` if needed):

```sh
./experiments/vst3_gain/aot_probe/run.sh
```
