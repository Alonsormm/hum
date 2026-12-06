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

## Rust VST3 wrapper

On macOS 14 or newer, add `--rust` to build `HumGainRust.vst3` with Rust 1.100.0 and [nice-plug](https://docs.rs/nice-plug/0.4.2/nice_plug/). The Dart worker collects continuous 64-frame Hum vectors across host callbacks. Rust reports the resulting 64-sample delay to the DAW. The C++ gain reference still processes each callback independently.

```sh
VST3_SDK_DIR="$PWD/build/vst3sdk" ./experiments/vst3_gain/run.sh --rust
```

The Rust test checks the reported latency and compares a stateful Hum filter and saturator against a direct Dart render under fixed and variable callback sizes, with a host stop/start between passes. The probe uses a separate test bundle under `build/vst3_gain/stateful`.

The Rust test supplies zero samples on silent channels and treats silence flags as optional. The C++ test also checks its handling of an omitted input bus and inconsistent input flags.

Both wrappers exchange audio synchronously with the worker. [`hum_cpal`](../../packages/hum_cpal/rust/src/playback.rs) demonstrates how to move this wait off the audio callback with preallocated SPSC queues. [`hum_codecs`](../../packages/hum_codecs/hook/build.dart) demonstrates building a native Rust asset for an app that starts in Dart. With VST3, the audio host starts in native code.

The [headless Flutter probe](embed_probe/README.md) also passes one stereo block from a native thread to a Dart AOT child isolate through Rust-owned memory in the same process.

## Dart AOT / Rust thread probe

Reproduces the `NativeCallable.isolateLocal` / `isolateGroupBound` foreign-thread abort on macOS (requires Rust with edition 2024 and Dart; set `DART` if needed):

```sh
./experiments/vst3_gain/aot_probe/run.sh
```
