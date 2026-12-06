import 'dart:ffi';

// The repo's workspace package config resolves the local Hum package.
// ignore: depend_on_referenced_packages
import 'package:hum/hum.dart';

const _channels = 2;
const _vectorSize = 64;
const _maxSupportedFrames = 1 << 20;
const _eintr = 4; // Darwin EINTR

void main(List<String> args) {
  if (args.length != 3) {
    throw ArgumentError(
      'Usage: hum_gain_worker <sampleRate> <maxFrames> <ipcFd>',
    );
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
  host.engine.configureInputs(_channels);
  final diagnostics = host.setGraph(root: gain);
  if (diagnostics.isNotEmpty) {
    throw StateError('Could not compile the Hum gain graph: $diagnostics');
  }

  final inputs = host.engine.inputs;
  final outputs = host.outputs;
  if (inputs.length != _channels || outputs.length != _channels) {
    throw StateError(
      'Expected $_channels stereo channels, '
      'got inputs=${inputs.length}, outputs=${outputs.length}',
    );
  }

  host.process(); // Warm up lazily created SIMD views before signaling readiness.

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
    // count followed by two packed Float32 planes.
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
      if (frames < 1 || frames > maxFrames) {
        throw StateError('Invalid host frame count: $frames');
      }
      final bytes = _channels * frames * sizeOf<Float>();
      if (!_transfer(read, errnoLocation, ipcFd, audioBytes, bytes)) return;
      for (var offset = 0; offset < frames; offset += _vectorSize) {
        final remaining = frames - offset;
        final count = remaining < _vectorSize ? remaining : _vectorSize;
        for (var channel = 0; channel < _channels; channel++) {
          final start = channel * frames + offset;
          inputs[channel].setRange(0, count, samples, start);
          if (count < _vectorSize) {
            // Padding is valid here because this gain graph is memoryless.
            inputs[channel].fillRange(count, _vectorSize, 0);
          }
        }
        host.process();
        for (var channel = 0; channel < _channels; channel++) {
          final start = channel * frames + offset;
          samples.setRange(start, start + count, outputs[channel]);
        }
      }
      if (!_transfer(write, errnoLocation, ipcFd, audioBytes, bytes)) return;
    }
  } finally {
    free(buffer);
    free(header);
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
