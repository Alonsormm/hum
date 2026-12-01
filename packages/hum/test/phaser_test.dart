import 'dart:math' as math;
import 'dart:typed_data';

import 'package:hum/hum.dart';
import 'package:test/test.dart';

double _rms(Float32List buf) {
  double sumSq = 0.0;
  for (int i = 0; i < buf.length; i++) {
    sumSq += buf[i] * buf[i];
  }
  return math.sqrt(sumSq / buf.length);
}

void main() {
  group('Phaser node', () {
    test(
      'declares expected inlets and outlets for mono, stereo, and toStereo',
      () {
        final osc = SineOscillator(frequency: const .value(440));
        final lfo = SineOscillator(frequency: const .value(0.5));

        final monoPhaser = Phaser.mono(input: osc.outlet);
        expect(monoPhaser.numChannels, equals(1));
        expect(monoPhaser.numOutputs, equals(1));
        expect(
          monoPhaser.inlets.length,
          equals(Phaser.audioInletOffset + 1),
        );
        expect(monoPhaser.inlets[Phaser.modulationInlet].source, isNull);
        expect(
          monoPhaser.inlets[Phaser.audioInletOffset].source,
          equals(osc.outlet),
        );
        expect(monoPhaser.outlets.length, equals(1));
        expect(monoPhaser.outlet, equals(monoPhaser.outlets.first));

        final oscL = SineOscillator(frequency: const .value(440));
        final oscR = SineOscillator(frequency: const .value(880));
        final stereoPhaser = Phaser.stereo(
          leftInput: oscL.outlet,
          rightInput: oscR.outlet,
          modulation: lfo.outlet,
        );
        expect(stereoPhaser.numChannels, equals(2));
        expect(stereoPhaser.numOutputs, equals(2));
        expect(
          stereoPhaser.inlets.length,
          equals(Phaser.audioInletOffset + 2),
        );
        expect(
          stereoPhaser.inlets[Phaser.modulationInlet].source,
          equals(lfo.outlet),
        );
        expect(stereoPhaser.outlets.length, equals(2));
        expect(stereoPhaser.left, equals(stereoPhaser.outlets[0]));
        expect(stereoPhaser.right, equals(stereoPhaser.outlets[1]));

        final toStereoPhaser = Phaser.toStereo(input: osc.outlet);
        expect(toStereoPhaser.numChannels, equals(1));
        expect(toStereoPhaser.numOutputs, equals(2));
        expect(
          toStereoPhaser.inlets.length,
          equals(Phaser.audioInletOffset + 1),
        );
        expect(toStereoPhaser.outlets.length, equals(2));
        expect(toStereoPhaser.left, equals(toStereoPhaser.outlets[0]));
        expect(toStereoPhaser.right, equals(toStereoPhaser.outlets[1]));
      },
    );

    test('validates configuration errors and canUpdate semantics', () {
      final osc = SineOscillator(frequency: const .value(440));
      final lfo = SineOscillator(frequency: const .value(1.0));

      final valid = Phaser.mono(input: osc.outlet, stages: 6);
      expect(valid.errors, isEmpty);

      final updatedDynamic = Phaser.mono(
        input: osc.outlet,
        stages: 6,
        rate: const .value(2.0),
        feedback: const .value(0.7),
        mix: const .value(0.4),
      );
      expect(
        valid.compare(updatedDynamic),
        equals(NodeComparisonResult.update),
      );

      final changedStages = Phaser.mono(input: osc.outlet, stages: 8);
      expect(
        valid.compare(changedStages),
        equals(NodeComparisonResult.replace),
      );

      final addedMod = Phaser.mono(
        input: osc.outlet,
        stages: 6,
        modulation: lfo.outlet,
      );
      expect(valid.compare(addedMod), equals(NodeComparisonResult.replace));

      final emptyChannels = Phaser(channels: const []);
      expect(
        emptyChannels.errors.any(
          (e) => e is AudioNodeParamError && e.param == 'channels',
        ),
        isTrue,
      );

      final badStages = Phaser.mono(input: osc.outlet, stages: 0);
      expect(
        badStages.errors.any(
          (e) => e is AudioNodeParamError && e.param == 'stages',
        ),
        isTrue,
      );

      final invertedFreqs = Phaser.mono(
        input: osc.outlet,
        minFreq: const .value(2000.0),
        maxFreq: const .value(500.0),
      );
      expect(
        invertedFreqs.errors.any(
          (e) => e is AudioNodeParamError && e.param == 'minFreq',
        ),
        isTrue,
      );

      final badInterp = Phaser.mono(input: osc.outlet, interpTime: -0.1);
      expect(
        badInterp.errors.any(
          (e) => e is AudioNodeParamError && e.param == 'interpTime',
        ),
        isTrue,
      );
    });

    test('100% dry passes input directly without modification', () {
      const sampleRate = 48000;
      const vectorSize = 128;
      const context = ProcessContext(
        sampleRate: sampleRate,
        vectorSize: vectorSize,
      );

      final proc = PhaserProcessor(
        numInputs: 1,
        numOutputs: 1,
        stages: 4,
        mix: 0.0,
      );

      final inBuf = Float32List(vectorSize);
      for (int i = 0; i < vectorSize; i++) {
        inBuf[i] = math.sin(2.0 * math.pi * 440.0 * i / sampleRate);
      }
      final outBuf = Float32List(vectorSize);

      proc.process(context, [inBuf], [outBuf]);

      for (int i = 0; i < vectorSize; i++) {
        expect(outBuf[i], closeTo(inBuf[i], 1e-6));
      }
    });

    test('2-stage allpass cascade creates a deep notch at break frequency', () {
      const sampleRate = 48000;
      const vectorSize = 256;
      const context = ProcessContext(
        sampleRate: sampleRate,
        vectorSize: vectorSize,
      );
      const notchFreq = 1000.0;

      final proc = PhaserProcessor(
        numInputs: 1,
        numOutputs: 1,
        stages: 2,
        rate: 0.0,
        depth: 0.0,
        minFreq: notchFreq,
        maxFreq: notchFreq,
        feedback: 0.0,
        mix: 0.5,
      );

      final inBuf = Float32List(vectorSize);
      final outBuf = Float32List(vectorSize);

      // Process several blocks so filter transients settle completely
      int sampleIndex = 0;
      for (int b = 0; b < 20; b++) {
        for (int i = 0; i < vectorSize; i++) {
          inBuf[i] = math.sin(
            2.0 * math.pi * notchFreq * sampleIndex / sampleRate,
          );
          sampleIndex++;
        }
        proc.process(context, [inBuf], [outBuf]);
      }

      // At notchFreq, 2 cascaded 1st-order allpass stages produce -180 deg shift,
      // cancelling dry at mix = 0.5.
      expect(_rms(outBuf), lessThan(1e-3));

      // DC signal should pass through at unity gain (0 deg phase shift)
      final dcProc = PhaserProcessor(
        numInputs: 1,
        numOutputs: 1,
        stages: 2,
        rate: 0.0,
        depth: 0.0,
        minFreq: notchFreq,
        maxFreq: notchFreq,
        feedback: 0.0,
        mix: 0.5,
      );
      final dcIn = Float32List(vectorSize)..fillRange(0, vectorSize, 1.0);
      final dcOut = Float32List(vectorSize);
      for (int b = 0; b < 20; b++) {
        dcProc.process(context, [dcIn], [dcOut]);
      }
      expect(dcOut.last, closeTo(1.0, 1e-3));
    });

    test(
      'supports configurable stage counts (4, 6, 8, 12) and remains stable',
      () {
        const sampleRate = 44100;
        const vectorSize = 256;
        const context = ProcessContext(
          sampleRate: sampleRate,
          vectorSize: vectorSize,
        );

        final inBuf = Float32List(vectorSize);
        for (int i = 0; i < vectorSize; i++) {
          // Harmonically rich test signal
          inBuf[i] =
              0.4 * math.sin(2.0 * math.pi * 220.0 * i / sampleRate) +
              0.3 * math.sin(2.0 * math.pi * 660.0 * i / sampleRate) +
              0.2 * math.sin(2.0 * math.pi * 1540.0 * i / sampleRate);
        }

        final outputsByStages = <int, Float32List>{};
        for (final stages in [4, 6, 8, 12]) {
          final proc = PhaserProcessor(
            numInputs: 1,
            numOutputs: 1,
            stages: stages,
            rate: 1.0,
            depth: 1.0,
            minFreq: 200.0,
            maxFreq: 3000.0,
            feedback: 0.7,
            mix: 0.5,
          );
          final outBuf = Float32List(vectorSize);
          for (int b = 0; b < 10; b++) {
            proc.process(context, [inBuf], [outBuf]);
          }

          for (int i = 0; i < vectorSize; i++) {
            expect(outBuf[i].isFinite, isTrue);
            expect(outBuf[i].abs(), lessThan(5.0));
          }
          outputsByStages[stages] = Float32List.fromList(outBuf);
        }

        // 4-stage and 12-stage outputs should measurably differ
        double maxDiff = 0.0;
        for (int i = 0; i < vectorSize; i++) {
          final d = (outputsByStages[4]![i] - outputsByStages[12]![i]).abs();
          if (d > maxDiff) maxDiff = d;
        }
        expect(maxDiff, greaterThan(0.05));
      },
    );

    test('positive and negative feedback remain bounded and alter timbre', () {
      const sampleRate = 44100;
      const vectorSize = 256;
      const context = ProcessContext(
        sampleRate: sampleRate,
        vectorSize: vectorSize,
      );

      final inBuf = Float32List(vectorSize);
      for (int i = 0; i < vectorSize; i++) {
        inBuf[i] = i == 0 ? 1.0 : 0.0; // impulse
      }

      Float32List runWithFeedback(double fb) {
        final proc = PhaserProcessor(
          numInputs: 1,
          numOutputs: 1,
          stages: 4,
          rate: 0.5,
          feedback: fb,
          mix: 0.5,
        );
        final outBuf = Float32List(vectorSize);
        proc.process(context, [inBuf], [outBuf]);
        for (int i = 0; i < vectorSize; i++) {
          expect(outBuf[i].isFinite, isTrue);
          expect(outBuf[i].abs(), lessThan(10.0));
        }
        return outBuf;
      }

      final zeroFb = runWithFeedback(0.0);
      final posFb = runWithFeedback(0.9);
      final negFb = runWithFeedback(-0.9);

      double diffPosZero = 0.0;
      double diffPosNeg = 0.0;
      for (int i = 0; i < vectorSize; i++) {
        diffPosZero = math.max(diffPosZero, (posFb[i] - zeroFb[i]).abs());
        diffPosNeg = math.max(diffPosNeg, (posFb[i] - negFb[i]).abs());
      }
      expect(diffPosZero, greaterThan(0.05));
      expect(diffPosNeg, greaterThan(0.05));
    });

    test(
      'stereo phaser generates quadrature-decorrelated left and right outputs',
      () {
        const sampleRate = 44100;
        const vectorSize = 256;
        const context = ProcessContext(
          sampleRate: sampleRate,
          vectorSize: vectorSize,
        );

        final proc = PhaserProcessor(
          numInputs: 1,
          numOutputs: 2,
          stages: 6,
          rate: 1.5,
          depth: 1.0,
          minFreq: 300.0,
          maxFreq: 2400.0,
          feedback: 0.6,
          mix: 0.5,
          stereoPhase: math.pi * 0.5,
        );

        final inBuf = Float32List(vectorSize);
        for (int i = 0; i < vectorSize; i++) {
          inBuf[i] = math.sin(2.0 * math.pi * 440.0 * i / sampleRate);
        }
        final outL = Float32List(vectorSize);
        final outR = Float32List(vectorSize);

        for (int b = 0; b < 8; b++) {
          proc.process(context, [inBuf], [outL, outR]);
        }

        double maxStereoDiff = 0.0;
        for (int i = 0; i < vectorSize; i++) {
          final d = (outL[i] - outR[i]).abs();
          if (d > maxStereoDiff) maxStereoDiff = d;
        }
        expect(maxStereoDiff, greaterThan(0.05));
      },
    );

    test('external CV modulation drives notch center frequency', () {
      const sampleRate = 48000;
      const vectorSize = 256;
      const context = ProcessContext(
        sampleRate: sampleRate,
        vectorSize: vectorSize,
      );
      const minFreq = 500.0;
      const maxFreq = 2000.0;

      // Helper: feed a sine at testFreq with constant CV (-1.0 -> minFreq, +1.0 -> maxFreq)
      double steadyStateRms(double testFreq, double cvValue) {
        final proc = PhaserProcessor(
          numInputs: 1,
          numOutputs: 1,
          stages: 2,
          depth: 1.0,
          minFreq: minFreq,
          maxFreq: maxFreq,
          feedback: 0.0,
          mix: 0.5,
          hasModulation: true,
        );

        final empty = Float32List(0);
        final modBuf = Float32List(vectorSize)
          ..fillRange(0, vectorSize, cvValue);
        final inBuf = Float32List(vectorSize);
        final outBuf = Float32List(vectorSize);

        int sampleIndex = 0;
        for (int b = 0; b < 20; b++) {
          for (int i = 0; i < vectorSize; i++) {
            inBuf[i] = math.sin(
              2.0 * math.pi * testFreq * sampleIndex / sampleRate,
            );
            sampleIndex++;
          }
          proc.process(
            context,
            [empty, empty, empty, empty, empty, empty, modBuf, inBuf],
            [outBuf],
          );
        }
        return _rms(outBuf);
      }

      // CV = -1.0 places the notch at minFreq (500 Hz)
      expect(steadyStateRms(minFreq, -1.0), lessThan(1e-3));
      expect(steadyStateRms(maxFreq, -1.0), greaterThan(0.2));

      // CV = +1.0 places the notch at maxFreq (2000 Hz)
      expect(steadyStateRms(maxFreq, 1.0), lessThan(1e-3));
      expect(steadyStateRms(minFreq, 1.0), greaterThan(0.2));
    });

    test('smooths parameter updates clicklessly via SmoothedValue', () {
      const sampleRate = 48000;
      const vectorSize = 64;
      const context = ProcessContext(
        sampleRate: sampleRate,
        vectorSize: vectorSize,
      );

      final proc = PhaserProcessor(
        numInputs: 1,
        numOutputs: 1,
        stages: 2,
        rate: 0.0,
        depth: 0.0,
        minFreq: 1000.0,
        maxFreq: 1000.0,
        feedback: 0.0,
        mix: 0.0,
        interpTime: 0.05,
      );

      final inBuf = Float32List(vectorSize);
      final outBuf = Float32List(vectorSize);

      // Prime allpass with 1000 Hz sine (wet = -dry)
      int sampleIndex = 0;
      for (int b = 0; b < 20; b++) {
        for (int i = 0; i < vectorSize; i++) {
          inBuf[i] = math.sin(
            2.0 * math.pi * 1000.0 * sampleIndex / sampleRate,
          );
          sampleIndex++;
        }
        proc.process(context, [inBuf], [outBuf]);
      }

      // Jump mix from 0.0 -> 0.5 via update()
      proc.update((
        rate: 0.0,
        depth: 0.0,
        minFreq: 1000.0,
        maxFreq: 1000.0,
        feedback: 0.0,
        mix: 0.5,
        stereoPhase: math.pi * 0.5,
        stages: 2,
        interpTime: 0.05,
      ));

      expect(proc.mix, equals(0.5));

      // First block after update should still have significant energy (ramping, not instant zero)
      for (int i = 0; i < vectorSize; i++) {
        inBuf[i] = math.sin(2.0 * math.pi * 1000.0 * sampleIndex / sampleRate);
        sampleIndex++;
      }
      proc.process(context, [inBuf], [outBuf]);
      final firstBlockRms = _rms(outBuf);
      expect(firstBlockRms, greaterThan(0.3));

      // After settling (> 0.05s = 2400 samples = ~38 blocks), notch reaches full depth
      for (int b = 0; b < 60; b++) {
        for (int i = 0; i < vectorSize; i++) {
          inBuf[i] = math.sin(
            2.0 * math.pi * 1000.0 * sampleIndex / sampleRate,
          );
          sampleIndex++;
        }
        proc.process(context, [inBuf], [outBuf]);
      }
      expect(_rms(outBuf), lessThan(1e-3));
    });

    test(
      'supports pipeline compilation, audio-rate params, and outlet extension',
      () {
        final osc = SawtoothOscillator(frequency: const .value(110));
        final lfo = SineOscillator(frequency: const .value(0.25));
        final phaser = osc.outlet.phaser(
          stages: 8,
          rate: const .value(0.6),
          depth: const .value(0.9),
          minFreq: const .value(250.0),
          maxFreq: const .value(3500.0),
          feedback: const .value(0.6),
          mix: const .value(0.5),
          modulation: lfo.outlet,
          toStereo: true,
        );

        final compiled = compilePipeline(
          roots: [phaser],
          context: const ProcessContext(sampleRate: 44100, vectorSize: 64),
        );
        expect(compiled.diagnostics, isEmpty);
        expect(compiled.pipeline, isNotNull);
        final pipeline = compiled.pipeline!;
        pipeline.process();
        expect(pipeline.outputs.length, equals(2));
        expect(pipeline.outputs[0].length, equals(64));
        expect(pipeline.outputs[1].length, equals(64));
        for (final out in pipeline.outputs) {
          for (int i = 0; i < out.length; i++) {
            expect(out[i].isFinite, isTrue);
          }
        }
      },
    );
  });
}
