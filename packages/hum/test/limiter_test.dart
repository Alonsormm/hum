import 'dart:math' as math;
import 'dart:typed_data';

import 'package:hum/hum.dart';
import 'package:test/test.dart';

List<Float32List> _limiterInputs(
  Float32List inL, {
  Float32List? inR,
  Float32List? ceiling,
  Float32List? release,
  Float32List? inputGain,
}) => [
  ceiling ?? Float32List(0),
  release ?? Float32List(0),
  inputGain ?? Float32List(0),
  inL,
  ?inR,
];

void main() {
  group('Limiter node topology & declarations', () {
    test('declares expected inlets and outlets for mono and stereo', () {
      final oscA = SineOscillator(frequency: const .value(440));
      final oscB = SineOscillator(frequency: const .value(880));

      final mono = Limiter.mono(oscA.outlet);
      expect(mono.numChannels, equals(1));
      expect(mono.inlets.length, equals(4)); // 3 params + 1 audio
      expect(
        mono.inlets[Limiter.ceilingInlet].index,
        equals(Limiter.ceilingInlet),
      );
      expect(
        mono.inlets[Limiter.releaseInlet].index,
        equals(Limiter.releaseInlet),
      );
      expect(
        mono.inlets[Limiter.inputGainInlet].index,
        equals(Limiter.inputGainInlet),
      );
      expect(
        mono.inlets[Limiter.audioInletOffset].source,
        equals(oscA.outlet),
      );
      expect(mono.outlets.length, equals(1));
      expect(mono.outlet, equals(mono.outlets.first));

      final stereo = Limiter.stereo(oscA.outlet, oscB.outlet);
      expect(stereo.numChannels, equals(2));
      expect(stereo.inlets.length, equals(5)); // 3 params + 2 audio
      expect(stereo.outlets.length, equals(2));
      expect(stereo.left, equals(stereo.outlets[0]));
      expect(stereo.right, equals(stereo.outlets[1]));
    });

    test('OutletLimiterExtension creates mono Limiter', () {
      final osc = SineOscillator(frequency: const .value(220));
      final lim = osc.outlet.limiter(
        ceiling: const .value(-1.0),
        release: const .value(0.08),
        inputGain: const .value(3.0),
        lookahead: 0.004,
      );

      expect(lim.numChannels, equals(1));
      expect(lim.ceiling.valueOrNull, equals(-1.0));
      expect(lim.release.valueOrNull, equals(0.08));
      expect(lim.inputGain.valueOrNull, equals(3.0));
      expect(lim.lookahead, equals(0.004));
    });

    test('validates parameter constraints in errors list', () {
      final osc = SineOscillator(frequency: const .value(440));

      expect(Limiter.mono(osc.outlet).errors, isEmpty);
      expect(Limiter.mono(osc.outlet, lookahead: 0.0).errors, isEmpty);
      expect(Limiter(channels: const []).errors, isNotEmpty);
      expect(
        Limiter.mono(osc.outlet, release: const .value(-0.01)).errors,
        isNotEmpty,
      );
      expect(
        Limiter.mono(osc.outlet, lookahead: -0.001).errors,
        isNotEmpty,
      );
      expect(
        Limiter.mono(osc.outlet, lookahead: double.infinity).errors,
        isNotEmpty,
      );
      expect(
        Limiter.mono(osc.outlet, ceiling: const .value(double.nan)).errors,
        isNotEmpty,
      );
      expect(
        Limiter.mono(
          osc.outlet,
          inputGain: const .value(double.infinity),
        ).errors,
        isNotEmpty,
      );
    });

    test(
      'canUpdate allows parameter updates but replaces on lookahead change',
      () {
        final osc = SineOscillator(frequency: const .value(440));
        final a = Limiter.mono(osc.outlet, ceiling: const .value(-1.0));
        final b = Limiter.mono(
          osc.outlet,
          ceiling: const .value(-3.0),
          release: const .value(0.100),
          inputGain: const .value(2.0),
        );
        final c = Limiter.mono(osc.outlet, lookahead: 0.010);

        expect(a.canUpdate(b), isTrue);
        expect(a.needsUpdate(b), isTrue);
        expect(a.canUpdate(c), isFalse);
      },
    );
  });

  group('LimiterProcessor DSP behavior', () {
    test('passes signals below ceiling unchanged after lookahead latency', () {
      const sampleRate = 1000;
      const vectorSize = 16;
      const context = ProcessContext(
        sampleRate: sampleRate,
        vectorSize: vectorSize,
      );
      // 4 ms at 1000 Hz = 4 samples lookahead.
      final processor = LimiterProcessor(
        numChannels: 1,
        ceiling: -0.5,
        release: 0.05,
        lookahead: 0.004,
      );

      final input = Float32List(vectorSize);
      for (int i = 0; i < vectorSize; i++) {
        input[i] = 0.25 * math.sin(i * 0.4);
      }
      final output = Float32List(vectorSize);

      processor.process(context, _limiterInputs(input), [output]);
      expect(processor.lookaheadSamples, equals(4));

      // First 4 samples are initial zero-padded delay line contents.
      for (int i = 0; i < 4; i++) {
        expect(output[i], equals(0.0));
      }
      // Remaining samples match delayed input with unity gain.
      for (int i = 4; i < vectorSize; i++) {
        expect(output[i], closeTo(input[i - 4], 1e-6));
      }
      expect(processor.gainReductionDb, equals(0.0));
    });

    test(
      'lookahead ramps gain down smoothly before transient and never overshoots',
      () {
        const sampleRate = 1000;
        const vectorSize = 32;
        const context = ProcessContext(
          sampleRate: sampleRate,
          vectorSize: vectorSize,
        );
        const ceilingDb = -6.0;
        final ceilingLinear = dbToGain(ceilingDb);

        // 5 ms at 1000 Hz = 5 samples lookahead.
        final processor = LimiterProcessor(
          numChannels: 1,
          ceiling: ceilingDb,
          release: 0.050,
          lookahead: 0.005,
        );

        // Quiet 0.25 signal followed by a massive 2.0 spike at index 10.
        final input = Float32List(vectorSize);
        for (int i = 0; i < vectorSize; i++) {
          input[i] = 0.25;
        }
        input[10] = 2.0;

        final output = Float32List(vectorSize);
        processor.process(context, _limiterInputs(input), [output]);

        // Zero overshoot across every sample in the block.
        for (int i = 0; i < vectorSize; i++) {
          expect(
            output[i].abs(),
            lessThanOrEqualTo(ceilingLinear + 1e-6),
            reason: 'sample $i exceeded ceiling',
          );
        }

        // The spike at input[10] exits at output[15] (10 + 5 samples lookahead).
        expect(output[15], closeTo(ceilingLinear, 1e-5));

        // Gain began attenuating smoothly ahead of the spike (at indices 10..14).
        expect(output[9], closeTo(0.25, 1e-5));
        expect(output[10], lessThan(0.25));
        expect(output[10], greaterThan(output[11]));
        expect(output[11], greaterThan(output[12]));
        expect(output[12], greaterThan(output[13]));
        expect(output[13], greaterThan(output[14]));
        expect(output[14], greaterThan(0.05));
      },
    );

    test(
      'zero-latency mode (lookahead: 0.0) clamps brickwall without delay',
      () {
        const context = ProcessContext(sampleRate: 48000, vectorSize: 16);
        const ceilingDb = -6.0;
        final ceilingLinear = dbToGain(ceilingDb);

        final processor = LimiterProcessor(
          numChannels: 1,
          ceiling: ceilingDb,
          release: 0.05,
          lookahead: 0.0,
        );

        final input = Float32List(16)..fillRange(0, 16, 0.2);
        input[4] = 2.0;
        input[5] = -1.5;

        final output = Float32List(16);
        processor.process(context, _limiterInputs(input), [output]);

        expect(processor.lookaheadSamples, equals(0));
        expect(output[3], closeTo(0.2, 1e-6));
        expect(output[4], closeTo(ceilingLinear, 1e-5));
        expect(output[5].abs(), lessThanOrEqualTo(ceilingLinear + 1e-6));
      },
    );

    test('inputGain drives signal into ceiling without overshooting', () {
      const context = ProcessContext(sampleRate: 1000, vectorSize: 64);
      const ceilingDb = -3.0;
      final ceilingLinear = dbToGain(ceilingDb);

      final processor = LimiterProcessor(
        numChannels: 1,
        ceiling: ceilingDb,
        release: 0.02,
        inputGain: 12.0, // +12 dB (~4x)
        lookahead: 0.004,
      );

      // 0.5 * ~3.98 = ~1.99 > ceiling (~0.7079)
      final input = Float32List(64);
      for (int i = 0; i < 64; i++) {
        input[i] = 0.5 * math.sin(i * 0.2);
      }

      final output = Float32List(64);
      processor.process(context, _limiterInputs(input), [output]);

      double maxOut = 0.0;
      for (final s in output) {
        if (s.abs() > maxOut) maxOut = s.abs();
      }
      expect(maxOut, lessThanOrEqualTo(ceilingLinear + 1e-6));
      expect(maxOut, closeTo(ceilingLinear, 0.05));
      expect(processor.gainReductionDb, greaterThan(5.0));
    });

    test('stereo linking attenuates both channels identically', () {
      const context = ProcessContext(sampleRate: 1000, vectorSize: 32);
      const ceilingDb = -6.0;
      final ceilingLinear = dbToGain(ceilingDb);

      final processor = LimiterProcessor(
        numChannels: 2,
        ceiling: ceilingDb,
        release: 0.05,
        lookahead: 0.004,
      );

      final inL = Float32List(32)..fillRange(0, 32, 1.0);
      final inR = Float32List(32)..fillRange(0, 32, 0.2);
      final outL = Float32List(32);
      final outR = Float32List(32);

      processor.process(
        context,
        _limiterInputs(inL, inR: inR),
        [outL, outR],
      );

      // After lookahead settles (index >= 8), L is at ceiling (~0.5) so gain is
      // 0.5, and R (0.2) must be attenuated by the exact same 0.5 gain -> 0.1.
      for (int i = 8; i < 32; i++) {
        expect(outL[i], closeTo(ceilingLinear, 1e-5));
        expect(outR[i], closeTo(0.2 * ceilingLinear, 1e-5));
      }
    });

    test('release time controls recovery speed after transient', () {
      const context = ProcessContext(sampleRate: 1000, vectorSize: 64);

      final fast = LimiterProcessor(
        numChannels: 1,
        ceiling: -6.0,
        release: 0.010,
        lookahead: 0.002,
      );
      final slow = LimiterProcessor(
        numChannels: 1,
        ceiling: -6.0,
        release: 0.200,
        lookahead: 0.002,
      );

      final input = Float32List(64)..fillRange(0, 64, 0.1);
      input[4] = 2.0;

      final outFast = Float32List(64);
      final outSlow = Float32List(64);
      fast.process(context, _limiterInputs(input), [outFast]);
      slow.process(context, _limiterInputs(input), [outSlow]);

      // 20 samples (~20 ms) after the spike, fast release should have recovered
      // closer to unity (0.1) than slow release.
      expect(outFast[26], greaterThan(outSlow[26]));
      expect(fast.envelopeGain, greaterThan(slow.envelopeGain));
    });

    test(
      'audio-rate ceiling modulation never overshoots even on abrupt drop',
      () {
        const context = ProcessContext(sampleRate: 1000, vectorSize: 32);

        final processor = LimiterProcessor(
          numChannels: 1,
          ceiling: null,
          release: 0.02,
          lookahead: 0.005,
        );

        final input = Float32List(32)..fillRange(0, 32, 0.8);
        final ceilBuf = Float32List(32);
        for (int i = 0; i < 32; i++) {
          // Drop ceiling abruptly from 0 dB (1.0) to -12 dB (~0.251) mid-block.
          ceilBuf[i] = i < 16 ? 0.0 : -12.0;
        }
        final output = Float32List(32);

        processor.process(
          context,
          _limiterInputs(input, ceiling: ceilBuf),
          [output],
        );

        for (int i = 0; i < 32; i++) {
          final allowed = dbToGain(ceilBuf[i]);
          expect(
            output[i].abs(),
            lessThanOrEqualTo(allowed + 1e-6),
            reason: 'sample $i exceeded automated ceiling',
          );
        }
      },
    );

    test('sanitizes non-finite input samples without poisoning state', () {
      const context = ProcessContext(sampleRate: 1000, vectorSize: 16);
      final processor = LimiterProcessor(
        numChannels: 1,
        ceiling: -1.0,
        release: 0.02,
        lookahead: 0.003,
      );

      final badInput = Float32List(16)..fillRange(0, 16, 0.3);
      badInput[4] = double.nan;
      badInput[5] = double.infinity;
      badInput[6] = double.negativeInfinity;

      final out = Float32List(16);
      processor.process(context, _limiterInputs(badInput), [out]);

      for (final s in out) {
        expect(s.isFinite, isTrue);
      }

      // Subsequent valid block recovers normally.
      final goodInput = Float32List(16)..fillRange(0, 16, 0.3);
      processor.process(context, _limiterInputs(goodInput), [out]);
      for (int i = 4; i < 16; i++) {
        expect(out[i], closeTo(0.3, 1e-5));
      }
    });

    test('in-place aliasing of input and output buffers is safe', () {
      const context = ProcessContext(sampleRate: 1000, vectorSize: 16);
      final processor = LimiterProcessor(
        numChannels: 1,
        ceiling: -6.0,
        release: 0.02,
        lookahead: 0.002,
      );
      final ceilingLinear = dbToGain(-6.0);

      final buf = Float32List(16)..fillRange(0, 16, 1.0);
      processor.process(context, _limiterInputs(buf), [buf]);

      for (final s in buf) {
        expect(s.abs(), lessThanOrEqualTo(ceilingLinear + 1e-6));
      }
      expect(buf[15], closeTo(ceilingLinear, 1e-5));
    });
  });

  group('Limiter telemetry & SyncAudioHost integration', () {
    test(
      'reports gain reduction telemetry when limiting and 0 when idle',
      () async {
        const context = ProcessContext(sampleRate: 48000, vectorSize: 64);
        final host = SyncAudioHost(
          context: context,
          telemetryInterval: const Duration(milliseconds: 10),
        );

        final osc = SineOscillator(frequency: const .value(440.0));
        final hot = Mult.mono(
          input: osc.outlet,
          value: const .value(2.0),
          interpTime: 0.0,
        );
        final limiter = Limiter.mono(
          hot.outlet,
          ceiling: const .value(-6.0),
          release: const .value(0.01),
        );
        final out = Out.mono(limiter.outlet);

        expect(host.setGraph(root: out), isEmpty);

        final channel = host.telemetryOf(limiter)!;
        final readings = <LimiterReading>[];
        final sub = channel.stream.listen(readings.add);

        final rendered = await host.renderBlocks(40);
        await Future<void>.delayed(Duration.zero);

        final ceilingLinear = dbToGain(-6.0);
        for (final block in rendered) {
          for (final s in block) {
            expect(s.abs(), lessThanOrEqualTo(ceilingLinear + 1e-6));
          }
        }

        expect(readings, isNotEmpty);
        final last = readings.last;
        expect(last.isLimiting, isTrue);
        expect(last.gainReductionDb, closeTo(12.04, 0.3));
        expect(last.inputPeak, closeTo(2.0, 0.05));
        expect(last.inputPeakDb, closeTo(6.02, 0.3));

        // Lower input below ceiling -> telemetry reports 0 dB GR once settled.
        host.update(
          hot,
          Mult.mono(
            input: osc.outlet,
            value: const .value(0.1),
            interpTime: 0.0,
          ).params,
        );
        await host.renderBlocks(120);
        await Future<void>.delayed(Duration.zero);

        expect(channel.latest!.isLimiting, isFalse);
        expect(channel.latest!.gainReductionDb, equals(0.0));
        expect(channel.latest!.inputPeak, closeTo(0.1, 0.01));

        await sub.cancel();
        await host.dispose();
      },
    );
  });
}
