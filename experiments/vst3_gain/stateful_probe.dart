import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

// The workspace package config resolves the local Hum checkout.
// ignore: depend_on_referenced_packages
import 'package:hum/hum.dart';

import 'worker.dart';

Future<void> main(List<String> args) async {
  if (args.length == 2 && args[0] == '--fixture') {
    writeStatefulFixture(args[1], graph: _statefulGraph);
  } else {
    await runWorker(args, graph: _statefulGraph);
  }
}

List<Outlet> _statefulGraph(In input) => [
  for (final channel in [input.left, input.right])
    Saturator.mono(
      SvfFilter(input: channel, cutoff: const .value(720)).lowpass,
      drive: const .value(4),
      mode: SaturationMode.algebraic,
    ).outlet,
];

/// Render a graph directly in Hum with a continuous input and write the input
/// and reference planes for the native VST3 verifier.
void writeStatefulFixture(
  String path, {
  required List<Outlet> Function(In) graph,
}) {
  const sampleRate = 48000;
  const frames = 8192;
  const vectorSize = streamingLatencyFrames;
  final host = SyncAudioHost(
    context: const ProcessContext(
      sampleRate: sampleRate,
      vectorSize: vectorSize,
    ),
  );
  host.engine.configureInputs(2);
  final diagnostics = host.setGraph(targetOutputs: graph(In.stereo()));
  if (diagnostics.isNotEmpty || host.outputs.length != 2) {
    throw StateError('Expected a stereo Hum graph: $diagnostics');
  }

  final source = List.generate(2, (channel) {
    final frequency = channel == 0 ? 110 : 147;
    return Float32List.fromList([
      for (var frame = 0; frame < frames; frame++)
        _testSample(frame, sampleRate, frequency),
    ]);
  });
  final result = List.generate(2, (_) => Float32List(frames));
  for (var cursor = 0; cursor < frames; cursor += vectorSize) {
    for (var channel = 0; channel < 2; channel++) {
      host.engine.inputs[channel].setRange(
        0,
        vectorSize,
        source[channel],
        cursor,
      );
    }
    host.process();
    for (var channel = 0; channel < 2; channel++) {
      result[channel].setRange(
        cursor,
        cursor + vectorSize,
        host.outputs[channel],
      );
    }
  }
  if (result.any((channel) => channel.every((sample) => sample == 0))) {
    throw StateError(
      'The reference graph returned a completely silent channel',
    );
  }

  final fixture = ByteData(8 + 4 * frames * Float32List.bytesPerElement)
    ..setUint32(0, sampleRate, Endian.little)
    ..setUint32(4, frames, Endian.little);
  var offset = 8;
  for (final plane in [...source, ...result]) {
    for (final sample in plane) {
      fixture.setFloat32(offset, sample, Endian.little);
      offset += Float32List.bytesPerElement;
    }
  }
  File(path).writeAsBytesSync(fixture.buffer.asUint8List());
}

double _testSample(int frame, int sampleRate, int frequency) {
  final segment = (frame ~/ 512) % 4;
  final amplitude = switch (segment) {
    0 => 0.14,
    1 => 0.035,
    2 => 0.0,
    _ => 0.09,
  };
  final phase = 2 * math.pi * frequency * frame / sampleRate;
  return amplitude * (math.sin(phase) + 0.25 * math.sin(2 * phase));
}
