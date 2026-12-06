# Hum Gain VST3 experiment

This is an Apple Silicon VST3 audio effect with one stereo Float32 input bus
and one stereo Float32 output bus. The effect is a fixed gain of 0.5. The DSP
runs in the local Hum checkout via `In.stereo`, `Mult.stereo`, and
`SyncAudioHost`. The plug-in can be loaded without Flutter or an audio device.

## Build and verify on macOS ARM64

Use Xcode, Git, Flutter 3.50.1 (Dart 3.14.0), and CMake 3.25 or later. The
script uses the FVM cache by default. Set `FLUTTER_SDK` if your SDK lives
elsewhere and `DEVELOPER_DIR` if Xcode is installed in a different location.
If `cmake` is absent, the script uses `uvx` to run CMake 4.1.2.

Run these commands from the Hum checkout.

```sh
fvm install 3.50.1
mkdir -p build
git clone --branch v3.8.1_build_84 --depth 1 --recurse-submodules \
  https://github.com/steinbergmedia/vst3sdk.git build/vst3sdk
VST3_SDK_DIR="$PWD/build/vst3sdk" ./experiments/vst3_gain/run.sh
```

The script uses the workspace lockfile, builds the ARM64 module and standalone
AOT worker, ad-hoc signs the bundle, and runs Steinberg's `validator` and a
separate numerical host test. It does not install the plug-in in the system
VST3 search path. The bundle is `build/vst3_gain/VST3/Release/HumGain.vst3`.

The numerical host creates the component through the SDK's VST3 loader and
calls `IAudioProcessor::process` from a separate thread. It checks 160 stereo
blocks at 44.1 and 48 kHz, with 1 to 512 frames, including odd sizes, aliased
input/output, all silence flag masks (with non-zero sentinel inputs), zero-frame
flushes, and missing input buses. The measured maximum absolute error was zero.
Steinberg's SDK 3.8.1 validator reported 47 passed and 0 failed.

## Audio boundary

The VST3 `setActive` starts one bundled `dart compile exe` worker per active
instance with the negotiated sample rate, maximum block size, and a dedicated
inherited IPC file descriptor (with `stdin`/`stdout` redirected to `/dev/null`
and `POSIX_SPAWN_CLOEXEC_DEFAULT` set). The worker creates the Hum graph,
configures two input buffers, warms it up, and signals readiness. VST3 `process`
copies the two planar Float32 channels into a preallocated staging buffer. The
private Unix socket carries an `int32` frame count and the two packed float
planes. The worker returns two packed float planes with the same number of
frames.

Hum uses a fixed `ProcessContext.vectorSize` that must be a multiple of four.
The worker processes vectors of 64 and pads the final partial vector. It only
returns the requested frames. The fixed gain is memoryless, so this gives the
expected output with no added sample delay. A stateful graph would advance
through the padding at every host callback. The next stateful test needs a
continuous FIFO to assemble complete Hum vectors and enough declared plugin
latency to return the resulting stream. Compare the existing fuzz graph with
an offline Hum render under different host block schedules after aligning for
that latency.

The socket exchange waits in `process` with a 100 ms timeout budget. A broken
or late exchange outputs silence and stays silent until reactivation. The
validator and numerical harness establish functional correctness on this Mac.
Audio deadline reliability and dropouts in a DAW remain unmeasured. This
prototype covers stereo Float32 and fixed gain. Automation, MIDI, an editor,
and other platforms are outside this test.

## Rust, Dart AOT, and Flutter

The C++ module uses Steinberg's SDK directly to keep this audio test focused on
Hum's block interface. A Rust VST3 wrapper can use the same worker contract.
Original NIH-plug's VST3 bindings are GPLv3. Nice-plug is a candidate for a
Rust wrapper with a similar API and MIT/Apache-2.0 VST3 bindings.
[NIH-plug licensing](https://github.com/robbert-vdh/nih-plug#licensing) and
[nice-plug with VST3 support](https://crates.io/crates/nice-plug/0.4.2).

The [Rust and Dart AOT probe](aot_probe/README.md) shows that a standalone AOT
snapshot exports snapshot sections and that an `isolateLocal` FFI callback
aborts from a Rust-created thread. The Dart SDK provides embedding examples
for a matching VM build. An in-process experiment still needs to establish
isolate ownership, compatibility with other runtimes in the host, and audio
scheduling constraints. [Dart SDK embedding examples](https://github.com/dart-lang/sdk/tree/fa8c1270c374c1346931583a17c3b7f278d3822d/samples/embedder).

`flutter_vst3` 0.2.0 provides a reference for an AOT worker per instance,
planar shared memory and ready/done signaling. Its host still waits briefly
for the current block and returns silence for late work. Shared memory could
replace this experiment's socket payloads. Scheduling and recovery still need
measurement. [Shared-memory host implementation](https://github.com/MelbourneDeveloper/flutter_vst3/blob/fd0bf945791289b911bc94232f50bfd09634a5ee/flutter_vst3/native/src/vst3_ipc_host.cpp#L205-L253).

For a Flutter editor, useful pieces include mounting Flutter into the host's
Cocoa `NSView` from `IPlugView`, packaging the Flutter frameworks, and
bridging parameter gestures via `beginEdit`, `performEdit`, and `endEdit`.
The macOS reference allows one Flutter editor owner per module and uses a
fallback for other views. Multiple open instances and editor reopening need
host tests. Keep editor messages and telemetry separate from audio.
[Cocoa editor and lifecycle](https://github.com/MelbourneDeveloper/flutter_vst3/blob/fd0bf945791289b911bc94232f50bfd09634a5ee/docs/FLUTTER_UI_SPEC.md#editor-lifecycle).
