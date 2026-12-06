# Dart AOT callbacks from a Rust thread

Run `bash experiments/vst3_gain/aot_probe/run.sh` from the repository root on
macOS with Dart 3.14.0 and Rust 1.100.0 on `PATH`. Set `DART` to the absolute
path to the Dart executable if you use an SDK manager.

The AOT-compiled Dart executable passes a synchronous FFI callback to a Rust
dylib. The callback returns 42 when invoked on the isolate's own thread. Calling
the same `NativeCallable.isolateLocal` from a Rust thread aborts the process.
`NativeCallable.isolateGroupBound` requires experimental shared data, which
the tested stable Dart runtime rejects. The script checks those three aborts
in separate processes.

`nm` shows the snapshot's two exports, `_kDartSnapshotData` and
`_kDartSnapshotText`. Loading that snapshot alone gives a native wrapper no C
function to call for DSP. The [Dart SDK embedding examples](https://github.com/dart-lang/sdk/tree/fa8c1270c374c1346931583a17c3b7f278d3822d/samples/embedder)
show how to load a snapshot with a matching VM build. That route still needs
an isolate ownership design and a way to keep GC and runtime scheduling off
the host audio thread. Dart's asynchronous `NativeCallable.listener` can be
invoked from a foreign thread and delivers its arguments through the isolate's
event loop, so it cannot synchronously return a processed host block.
