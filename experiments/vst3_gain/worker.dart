import 'dart:ffi';
import 'dart:typed_data';

// The repo's workspace package config resolves the local Hum package.
// ignore: depend_on_referenced_packages
import 'package:hum/hum.dart';

const _channels = 2;
const streamingLatencyFrames = 64;
const _maxSupportedFrames = 1 << 20;
const _eintr = 4; // Darwin EINTR

Future<void> main(List<String> args) => runWorker(args);

/// Serves planar stereo buffers on the native wrapper's inherited socket.
///
/// Custom graphs require streaming mode and return two outlets in stereo order.
Future<void> runWorker(
  List<String> args, {
  List<Outlet> Function(In)? graph,
}) async {
  final streaming = args.length == 4 && args[3] == '--streaming';
  if (args.length != 3 && !streaming) {
    throw ArgumentError(
      'Usage: hum_gain_worker <sampleRate> <maxFrames> <ipcFd> [--streaming]',
    );
  }
  if (!streaming && graph != null) {
    throw ArgumentError('Custom graphs require --streaming');
  }
  final sampleRate = int.parse(args[0]);
  final maxFrames = int.parse(args[1]);
  final ipcFd = int.parse(args[2]);
  if (sampleRate < 1 ||
      maxFrames < 1 ||
      maxFrames > _maxSupportedFrames ||
      ipcFd < 0) {
    throw RangeError(
      'Invalid worker arguments: '
      'sampleRate=$sampleRate, maxFrames=$maxFrames, ipcFd=$ipcFd',
    );
  }

  final libc = DynamicLibrary.process();
  final allocate = libc
      .lookupFunction<
        Pointer<Void> Function(Size),
        Pointer<Void> Function(int)
      >('malloc');
  final free = libc
      .lookupFunction<
        Void Function(Pointer<Void>),
        void Function(Pointer<Void>)
      >('free');
  final read = libc
      .lookupFunction<
        IntPtr Function(Int, Pointer<Uint8>, Size),
        int Function(int, Pointer<Uint8>, int)
      >('read');
  final write = libc
      .lookupFunction<
        IntPtr Function(Int, Pointer<Uint8>, Size),
        int Function(int, Pointer<Uint8>, int)
      >('write');
  final errnoLocation = libc
      .lookupFunction<Pointer<Int32> Function(), Pointer<Int32> Function()>(
        '__error',
      );
  final buildGraph = graph ?? _gainGraph;
  var host = _createHost(sampleRate, buildGraph);
  var renderer = streaming ? _StreamingRenderer(host) : null;
  if (!streaming) host.process(); // Warm up the legacy memoryless gain graph.

  final header = allocate(sizeOf<Int32>());
  final buffer = allocate(_channels * maxFrames * sizeOf<Float>());
  try {
    if (header == nullptr || buffer == nullptr) {
      throw StateError('Could not allocate the audio buffers');
    }
    final headerBytes = header.cast<Uint8>();
    final frameCount = header.cast<Int32>();
    final audioBytes = buffer.cast<Uint8>();
    final samples = buffer.cast<Float>().asTypedList(_channels * maxFrames);

    // The socket is inherited on ipcFd (stdout is /dev/null to avoid protocol
    // corruption). The first word signals readiness; each request is a frame
    // count followed by two packed Float32 planes. In streaming mode, a zero
    // count resets the entire graph and delay line without returning audio.
    frameCount.value = 1;
    if (!_transfer(write, errnoLocation, ipcFd, headerBytes, sizeOf<Int32>())) {
      return;
    }
    while (_transfer(
      read,
      errnoLocation,
      ipcFd,
      headerBytes,
      sizeOf<Int32>(),
    )) {
      final frames = frameCount.value;
      if (frames == 0 && streaming) {
        await host.dispose();
        host = _createHost(sampleRate, buildGraph);
        renderer = _StreamingRenderer(host);
        continue;
      }
      if (frames < 1 || frames > maxFrames) {
        throw StateError('Invalid host frame count: $frames');
      }
      final bytes = _channels * frames * sizeOf<Float>();
      if (!_transfer(read, errnoLocation, ipcFd, audioBytes, bytes)) return;
      if (renderer != null) {
        renderer.process(samples, frames);
      } else {
        _processGainBlock(host, samples, frames);
      }
      if (!_transfer(write, errnoLocation, ipcFd, audioBytes, bytes)) return;
    }
  } finally {
    free(buffer);
    free(header);
    await host.dispose();
  }
}

SyncAudioHost _createHost(int sampleRate, List<Outlet> Function(In) graph) {
  final outputs = graph(In.stereo());
  if (outputs.length != _channels) {
    throw StateError('Expected $_channels stereo graph outlets');
  }
  final host = SyncAudioHost(
    context: ProcessContext(
      sampleRate: sampleRate,
      vectorSize: streamingLatencyFrames,
    ),
  );
  host.engine.configureInputs(_channels);
  final diagnostics = host.setGraph(targetOutputs: outputs);
  if (diagnostics.isNotEmpty) {
    throw StateError('Could not compile the Hum graph: $diagnostics');
  }
  return host;
}

List<Outlet> _gainGraph(In input) => Mult.stereo(
  value: const .value(0.5),
  leftInput: input.left,
  rightInput: input.right,
  interpTime: 0,
).outlets;

void _processGainBlock(SyncAudioHost host, Float32List samples, int frames) {
  final vectorSize = host.context.vectorSize;
  final inputs = host.engine.inputs;
  final outputs = host.outputs;
  for (var offset = 0; offset < frames; offset += vectorSize) {
    final remaining = frames - offset;
    final count = remaining < vectorSize ? remaining : vectorSize;
    for (var channel = 0; channel < _channels; channel++) {
      final start = channel * frames + offset;
      inputs[channel].setRange(0, count, samples, start);
      if (count < vectorSize) {
        // Padding is valid here because this gain graph is memoryless.
        inputs[channel].fillRange(count, vectorSize, 0);
      }
    }
    host.process();
    for (var channel = 0; channel < _channels; channel++) {
      final start = channel * frames + offset;
      samples.setRange(start, start + count, outputs[channel]);
    }
  }
}

class _StreamingRenderer {
  _StreamingRenderer(this.host) {
    for (final output in host.outputs) {
      output.fillRange(0, host.context.vectorSize, 0);
    }
  }

  final SyncAudioHost host;
  int _cursor = 0;

  void process(Float32List samples, int frames) {
    final vectorSize = host.context.vectorSize;
    final inputs = host.engine.inputs;
    final outputs = host.outputs;
    var offset = 0;
    while (offset < frames) {
      final capacity = vectorSize - _cursor;
      final remaining = frames - offset;
      final count = remaining < capacity ? remaining : capacity;
      for (var channel = 0; channel < _channels; channel++) {
        final start = channel * frames + offset;
        inputs[channel].setRange(_cursor, _cursor + count, samples, start);
        samples.setRange(start, start + count, outputs[channel], _cursor);
      }
      offset += count;
      _cursor += count;
      // Emit the previous vector while collecting the next vector. A partial
      // vector stays in the engine's input buffers across host callbacks.
      if (_cursor == vectorSize) {
        host.process();
        _cursor = 0;
      }
    }
  }
}

bool _transfer(
  int Function(int, Pointer<Uint8>, int) operation,
  Pointer<Int32> Function() errnoLocation,
  int fd,
  Pointer<Uint8> address,
  int length,
) {
  var offset = 0;
  while (offset < length) {
    final done = operation(fd, address + offset, length - offset);
    if (done > 0) {
      offset += done;
      continue;
    }
    if (done < 0 && errnoLocation().value == _eintr) continue;
    return false;
  }
  return true;
}
