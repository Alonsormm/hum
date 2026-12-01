import 'dart:typed_data';

import 'package:hum/hum.dart';
import 'package:test/test.dart';

void main() {
  group('Clock node', () {
    test('declares expected inlets and outlets', () {
      final clock = Clock(
        frequency: const .value(4.0),
        pulseWidth: const .value(0.25),
      );

      expect(clock.inlets.length, equals(2));
      expect(clock.inlets[Clock.freqInlet].index, equals(Clock.freqInlet));
      expect(
        clock.inlets[Clock.pulseWidthInlet].index,
        equals(Clock.pulseWidthInlet),
      );
      expect(clock.outlets.length, equals(2));
      expect(clock.gate, equals(clock.outlets[Clock.gateOutlet]));
      expect(clock.trigger, equals(clock.outlets[Clock.triggerOutlet]));
    });

    test('Clock.bpm sets frequency correctly', () {
      final clock = Clock.bpm(120);
      expect(clock.frequency.valueOrNull, equals(2.0));

      final fastClock = Clock.bpm(240);
      expect(fastClock.frequency.valueOrNull, equals(4.0));
    });

    test('generates unipolar gate and single-sample trigger impulses', () {
      // 10 Hz at 80 Hz sample rate => 8 samples per cycle
      const sampleRate = 80;
      const vectorSize = 8;
      final context = const ProcessContext(
        sampleRate: sampleRate,
        vectorSize: vectorSize,
      );

      final clock = Clock(
        frequency: const .value(10.0),
        pulseWidth: const .value(0.5), // 4 samples high, 4 samples low
      );
      final processor = clock.createProcessor();

      final gateOut = Float32List(vectorSize);
      final triggerOut = Float32List(vectorSize);
      processor.process(context, [], [gateOut, triggerOut]);

      // Gate: First 4 samples should be 1.0 (phase < 0.5), remaining 4 samples 0.0
      expect(gateOut.sublist(0, 4), equals([1.0, 1.0, 1.0, 1.0]));
      expect(gateOut.sublist(4, 8), equals([0.0, 0.0, 0.0, 0.0]));

      // Trigger: ONLY sample 0 should be 1.0, remaining 7 samples 0.0
      expect(triggerOut[0], equals(1.0));
      for (int i = 1; i < vectorSize; i++) {
        expect(
          triggerOut[i],
          equals(0.0),
          reason: 'Trigger at index $i should be 0.0',
        );
      }

      // Process second block (cycle 2)
      final gateOut2 = Float32List(vectorSize);
      final triggerOut2 = Float32List(vectorSize);
      processor.process(context, [], [gateOut2, triggerOut2]);

      // Cycle 2 trigger should fire again on sample 0
      expect(triggerOut2[0], equals(1.0));
      for (int i = 1; i < vectorSize; i++) {
        expect(triggerOut2[i], equals(0.0));
      }
    });

    test(
      'can be compiled in AudioPipeline targeting both gate and trigger',
      () {
        final clock = Clock.bpm(120);
        final context = const ProcessContext(sampleRate: 44100, vectorSize: 64);
        final pipeline = compilePipeline(
          targetOutputs: [clock.gate, clock.trigger],
          context: context,
        ).pipeline!;
        pipeline.process();
        expect(pipeline.outputs.length, equals(2));
        expect(pipeline.outputs[0].length, equals(64));
        expect(pipeline.outputs[1].length, equals(64));

        // Gate starts high at phase 0
        expect(pipeline.outputs[0][0], equals(1.0));
        // Trigger impulse on sample 0
        expect(pipeline.outputs[1][0], equals(1.0));
        // Trigger is 0.0 on subsequent samples
        expect(pipeline.outputs[1][1], equals(0.0));
      },
    );

    test('emits phase, tickCount, and gate state via TelemetryNode', () async {
      const context = ProcessContext(sampleRate: 1000, vectorSize: 20);
      final host = SyncAudioHost(
        context: context,
        telemetryInterval: const Duration(milliseconds: 10),
      );

      // 20 Hz -> 50 samples per cycle (100 samples = 2 cycles, 2 ticks).
      final clock = Clock(
        frequency: const .value(20.0),
        pulseWidth: const .value(0.5),
      );
      expect(host.setGraph(root: Out.mono(clock.trigger)), isEmpty);

      final channel = host.telemetryOf(clock)!;
      final readings = <ClockReading>[];
      final sub = channel.stream.listen(readings.add);

      // 5 blocks * 20 = 100 samples -> 2 full cycles, ending at phase 0.0 (willTrigger).
      await host.renderBlocks(5);
      await Future<void>.delayed(Duration.zero);

      expect(readings, isNotEmpty);
      final last = readings.last;
      expect(last.tickCount, equals(2));
      expect(last.phase, closeTo(0.0, 1e-4));
      expect(last.isHigh, isFalse);

      await sub.cancel();
      await host.dispose();
    });

    test(
      'ClockProcessor writeTelemetry tracks state and skips idle flushes',
      () {
        const context = ProcessContext(sampleRate: 120, vectorSize: 12);
        // 10 Hz at 120 Hz -> 12 samples/cycle, pulseWidth 0.5 -> 6 high, 6 low.
        final proc = ClockProcessor(frequency: 10.0, pulseWidth: 0.5);
        final gate = Float32List(12);
        final trig = Float32List(12);
        final telemetry = Float32List(3);

        expect(proc.writeTelemetry(telemetry, 0), isFalse);

        proc.process(context, [], [gate, trig]);
        expect(proc.writeTelemetry(telemetry, 0), isTrue);
        expect(telemetry[0], closeTo(0.0, 1e-6));
        expect(telemetry[1], equals(1.0));
        expect(telemetry[2], equals(0.0)); // last sample (11) was low
        expect(proc.writeTelemetry(telemetry, 0), isFalse);

        // 5 Hz at 120 Hz -> 12 samples = half cycle -> phase = 0.5, sample 11 high.
        final halfProc = ClockProcessor(frequency: 5.0, pulseWidth: 0.5);
        halfProc.process(context, [], [gate, trig]);
        expect(halfProc.writeTelemetry(telemetry, 0), isTrue);
        expect(telemetry[0], closeTo(0.5, 1e-6));
        expect(telemetry[1], equals(1.0));
        expect(telemetry[2], equals(1.0));
      },
    );
  });
}
