import 'dart:ffi';
import 'dart:isolate';

// The generated Flutter app declares Hum as a local dependency.
// ignore: depend_on_referenced_packages
import 'package:hum/hum.dart';

const _frames = 64;

Future<void> main() => Isolate.run(_process);

Future<void> _process() async {
  final library = DynamicLibrary.process();
  final takeBlock = library
      .lookupFunction<Pointer<Float> Function(), Pointer<Float> Function()>(
        'probe_take_block',
      );
  final submit = library.lookupFunction<Void Function(), void Function()>(
    'probe_submit_output',
  );
  final host = SyncAudioHost(
    context: const ProcessContext(sampleRate: 48000, vectorSize: _frames),
  );
  final input = In.stereo();
  host.engine.configureInputs(2);
  final diagnostics = host.setGraph(
    root: Mult.stereo(
      leftInput: input.left,
      rightInput: input.right,
      value: const .value(0.5),
    ),
  );
  if (diagnostics.isNotEmpty) throw StateError('$diagnostics');

  var pointer = takeBlock();
  while (pointer == nullptr) {
    await Future<void>.delayed(const Duration(milliseconds: 1));
    pointer = takeBlock();
  }
  final block = pointer.asTypedList(2 * _frames);
  for (var channel = 0; channel < 2; channel++) {
    host.engine.inputs[channel].setRange(0, _frames, block, channel * _frames);
  }
  host.process();
  for (var channel = 0; channel < 2; channel++) {
    block.setRange(
      channel * _frames,
      (channel + 1) * _frames,
      host.outputs[channel],
    );
  }
  submit();
}
