import 'dart:ffi';

// The repo's workspace package config resolves the local Hum package.
// ignore: depend_on_referenced_packages
import 'package:hum/hum.dart';

const _vectorSize = 64;

void main(List<String> args) {
  final sampleRate = int.parse(args[0]);
  final maxFrames = int.parse(args[1]);
  final host = SyncAudioHost(
    context: ProcessContext(sampleRate: sampleRate, vectorSize: _vectorSize),
  );
  final input = In.stereo();
  final gain = Mult.stereo(
    value: const .value(0.5),
    leftInput: input.left,
    rightInput: input.right,
    interpTime: 0,
  );
  host.engine.configureInputs(2);
  final diagnostics = host.setGraph(root: gain);
  if (diagnostics.isNotEmpty) {
    throw StateError('Could not compile the Hum gain graph: $diagnostics');
  }

  host.process(); // Warm up lazily created SIMD views before signaling readiness.

  final libc = DynamicLibrary.open('/usr/lib/libSystem.B.dylib');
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
  final header = allocate(sizeOf<Int32>());
  final buffer = allocate(2 * maxFrames * sizeOf<Float>());
  try {
    if (header == nullptr || buffer == nullptr) {
      throw StateError('Could not allocate the audio buffers');
    }
    final headerBytes = header.cast<Uint8>();
    final frameCount = header.cast<Int32>();
    final audioBytes = buffer.cast<Uint8>();
    final samples = buffer.cast<Float>().asTypedList(2 * maxFrames);
    final inputs = host.engine.inputs;
    final outputs = host.outputs;

    // The socket is inherited as stdin and stdout. The first word is readiness;
    // then each request is a frame count followed by two packed Float32 planes.
    frameCount.value = 1;
    if (!_transfer(write, 1, headerBytes, sizeOf<Int32>())) return;
    while (_transfer(read, 0, headerBytes, sizeOf<Int32>())) {
      final frames = frameCount.value;
      if (frames < 1 || frames > maxFrames) {
        throw StateError('Invalid host frame count: $frames');
      }
      final bytes = 2 * frames * sizeOf<Float>();
      if (!_transfer(read, 0, audioBytes, bytes)) return;
      for (var offset = 0; offset < frames; offset += _vectorSize) {
        final remaining = frames - offset;
        final count = remaining < _vectorSize ? remaining : _vectorSize;
        for (var channel = 0; channel < 2; channel++) {
          final start = channel * frames + offset;
          inputs[channel].setRange(0, count, samples, start);
          // Padding is valid here because this gain graph is memoryless.
          inputs[channel].fillRange(count, _vectorSize, 0);
        }
        host.process();
        for (var channel = 0; channel < 2; channel++) {
          final start = channel * frames + offset;
          samples.setRange(start, start + count, outputs[channel]);
        }
      }
      if (!_transfer(write, 1, audioBytes, bytes)) return;
    }
  } finally {
    free(buffer);
    free(header);
  }
}

bool _transfer(
  int Function(int, Pointer<Uint8>, int) operation,
  int fd,
  Pointer<Uint8> address,
  int length,
) {
  var offset = 0;
  while (offset < length) {
    final done = operation(fd, address + offset, length - offset);
    if (done <= 0) return false;
    offset += done;
  }
  return true;
}
