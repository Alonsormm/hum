import 'dart:typed_data';

import 'package:hum/hum.dart';
import 'package:test/test.dart';

void main() {
  group('Adsr node', () {
    test('declares expected inlets and outlets', () {
      final dummyClock = Clock.bpm(120);
      final adsr = Adsr(
        gate: dummyClock.gate,
        attack: const .value(0.02),
        decay: const .value(0.05),
        sustain: const .value(0.6),
        release: const .value(0.1),
      );

      expect(adsr.inlets.length, equals(5));
      expect(adsr.inlets[Adsr.gateInlet].source, equals(dummyClock.gate));
      expect(adsr.inlets[Adsr.attackInlet].source, isNull);
      expect(adsr.inlets[Adsr.decayInlet].source, isNull);
      expect(adsr.inlets[Adsr.sustainInlet].source, isNull);
      expect(adsr.inlets[Adsr.releaseInlet].source, isNull);
      expect(adsr.outlets.length, equals(1));
      expect(adsr.outlet, equals(adsr.outlets.first));

      final mod = Clock.bpm(60);
      final modAdsr = Adsr(
        gate: dummyClock.gate,
        attack: .signal(mod.gate),
        decay: .signal(mod.trigger),
        sustain: .signal(mod.gate),
        release: .signal(mod.trigger),
      );
      expect(modAdsr.inlets[Adsr.attackInlet].source, equals(mod.gate));
      expect(modAdsr.inlets[Adsr.decayInlet].source, equals(mod.trigger));
      expect(modAdsr.inlets[Adsr.sustainInlet].source, equals(mod.gate));
      expect(modAdsr.inlets[Adsr.releaseInlet].source, equals(mod.trigger));
    });

    test('stays idle at 0.0 when gate is low', () {
      final dummyClock = Clock.bpm(120);
      final adsr = Adsr(gate: dummyClock.gate);
      final processor = adsr.createProcessor();

      const vectorSize = 32;
      final context = const ProcessContext(
        sampleRate: 44100,
        vectorSize: vectorSize,
      );

      final inputs = [Float32List(vectorSize)]; // All zeroes
      final outputs = [Float32List(vectorSize)];

      processor.process(context, inputs, outputs);

      for (int i = 0; i < vectorSize; i++) {
        expect(outputs[0][i], equals(0.0));
      }
      expect(processor.state, equals(AdsrState.idle));
    });

    test('cycles through Attack -> Decay -> Sustain -> Release in linear mode', () {
      const sampleRate = 1000;
      const vectorSize = 100;
      final context = const ProcessContext(
        sampleRate: sampleRate,
        vectorSize: vectorSize,
      );

      final dummyClock = Clock.bpm(120);
      final adsr = Adsr(
        gate: dummyClock.gate,
        attack: const .value(0.02), // 20 samples
        decay: const .value(0.03), // 30 samples
        sustain: const .value(0.5), // holds at 0.5
        release: const .value(0.02), // 20 samples
        curve: EnvelopeCurve.linear,
      );
      final processor = adsr.createProcessor();

      // Block 1: Gate is held HIGH for 60 samples, then released LOW at sample 60
      final gate1 = Float32List(vectorSize);
      for (int i = 0; i < 60; i++) {
        gate1[i] = 1.0;
      }
      final out1 = [Float32List(vectorSize)];
      processor.process(context, [gate1], out1);

      // Attack phase: starts rising, hits 1.0 around sample 19-20
      expect(out1[0][0], greaterThan(0.0));
      expect(out1[0][19], closeTo(1.0, 0.01));
      expect(out1[0][20], closeTo(1.0, 0.02));

      // Decay phase: falls from 1.0 down to sustain 0.5 around sample 50 (20 + 30)
      expect(out1[0][50], closeTo(0.5, 0.02));

      // Sustain phase: stays at 0.5 until sample 60
      expect(out1[0][58], closeTo(0.5, 0.02));

      // Release phase begins at sample 60: drops to 0.0 by sample 80 (60 + 20)
      expect(out1[0][65], lessThan(0.5));
      expect(out1[0][85], equals(0.0));
      expect(processor.state, equals(AdsrState.idle));
    });

    test('cycles through Attack -> Decay -> Sustain -> Release in exponential mode', () {
      const sampleRate = 1000;
      const vectorSize = 100;
      final context = const ProcessContext(
        sampleRate: sampleRate,
        vectorSize: vectorSize,
      );

      final dummyClock = Clock.bpm(120);
      final adsr = Adsr(
        gate: dummyClock.gate,
        attack: const .value(0.015),
        decay: const .value(0.03),
        sustain: const .value(0.4),
        release: const .value(0.02),
        curve: EnvelopeCurve.exponential,
      );
      final processor = adsr.createProcessor();

      final gate = Float32List(vectorSize);
      for (int i = 0; i < 60; i++) {
        gate[i] = 1.0;
      }
      final out = [Float32List(vectorSize)];
      processor.process(context, [gate], out);

      // Reaches peak 1.0
      double peak = 0.0;
      for (int i = 0; i < 60; i++) {
        if (out[0][i] > peak) peak = out[0][i];
      }
      expect(peak, closeTo(1.0, 0.01));

      // Decays toward sustain level 0.4
      expect(out[0][55], closeTo(0.4, 0.05));

      // Discharges to 0.0 during release
      expect(out[0][95], equals(0.0));
      expect(processor.state, equals(AdsrState.idle));
    });

    test('smoothly retriggers from current level without pops or clicks', () {
      const sampleRate = 1000;
      const vectorSize = 52;
      final context = const ProcessContext(
        sampleRate: sampleRate,
        vectorSize: vectorSize,
      );

      final dummyClock = Clock.bpm(120);
      final adsr = Adsr(
        gate: dummyClock.gate,
        attack: const .value(0.02),
        decay: const .value(0.02),
        sustain: const .value(0.5),
        release: const .value(0.05),
      );
      final processor = adsr.createProcessor();

      // Trigger note on, then release at sample 25
      final gate1 = Float32List(vectorSize);
      for (int i = 0; i < 25; i++) {
        gate1[i] = 1.0;
      }
      final out1 = [Float32List(vectorSize)];
      processor.process(context, [gate1], out1);

      // Envelope is releasing mid-way at sample 51
      final releaseLevel = out1[0][51];
      expect(releaseLevel, greaterThan(0.1));
      expect(processor.state, equals(AdsrState.release));

      // Re-trigger note on immediately at sample 0 of block 2
      final gate2 = Float32List(vectorSize);
      for (int i = 0; i < vectorSize; i++) {
        gate2[i] = 1.0;
      }
      final out2 = [Float32List(vectorSize)];
      processor.process(context, [gate2], out2);

      // First sample of re-trigger should start smoothly near releaseLevel, not jump to 0.0!
      expect(out2[0][0], greaterThan(releaseLevel));
      expect(out2[0][0], lessThan(releaseLevel + 0.15));

      // Output reaches peak 1.0 during attack, then decays toward sustain 0.5
      double peak = 0.0;
      for (int i = 0; i < vectorSize; i++) {
        if (out2[0][i] > peak) peak = out2[0][i];
      }
      expect(peak, closeTo(1.0, 0.01));
      expect(out2[0][45], closeTo(0.5, 0.05));
    });

    test('wires together Clock and Adsr in an AudioPipeline', () {
      final clock = Clock.bpm(120, pulseWidth: const .value(0.5));
      final adsr = Adsr(
        gate: clock.gate,
        attack: const .value(0.01),
        decay: const .value(0.02),
        sustain: const .value(0.5),
        release: const .value(0.02),
      );

      final context = const ProcessContext(sampleRate: 44100, vectorSize: 64);
      final pipeline = compilePipeline(root: adsr, context: context).pipeline!;
      pipeline.process();
      expect(pipeline.outputs.length, equals(1));
      expect(pipeline.outputs[0].length, equals(64));

      // Because clock starts high, adsr immediately enters attack and starts rising
      expect(pipeline.outputs[0][0], greaterThan(0.0));
      expect(pipeline.outputs[0][63], greaterThan(pipeline.outputs[0][0]));
    });

    test('supports signal-modulated attack, decay, sustain, and release', () {
      const sampleRate = 1000;
      const vectorSize = 120;
      final context = const ProcessContext(
        sampleRate: sampleRate,
        vectorSize: vectorSize,
      );

      final dummy = Clock.bpm(120);
      final adsr = Adsr(
        gate: dummy.gate,
        attack: .signal(dummy.gate),
        decay: .signal(dummy.gate),
        sustain: .signal(dummy.gate),
        release: .signal(dummy.gate),
        curve: EnvelopeCurve.linear,
      );
      final processor = adsr.createProcessor();
      expect(processor.attack, isNull);
      expect(processor.decay, isNull);
      expect(processor.sustain, isNull);
      expect(processor.release, isNull);

      final gate = Float32List(vectorSize);
      final attackBuf = Float32List(vectorSize);
      final decayBuf = Float32List(vectorSize);
      final sustainBuf = Float32List(vectorSize);
      final releaseBuf = Float32List(vectorSize);

      for (int i = 0; i < vectorSize; i++) {
        gate[i] = i < 70 ? 1.0 : 0.0;
        attackBuf[i] = 0.01; // 10 samples
        decayBuf[i] = 0.02; // 20 samples
        sustainBuf[i] = i < 50 ? 0.4 : 0.8; // changes mid-sustain
        releaseBuf[i] = 0.02; // 20 samples
      }

      final outputs = [Float32List(vectorSize)];
      processor.process(
        context,
        [gate, attackBuf, decayBuf, sustainBuf, releaseBuf],
        outputs,
      );

      final out = outputs[0];
      // Peaks at sample 9 (10-sample linear attack)
      expect(out[9], closeTo(1.0, 0.01));
      // Decays to sustain 0.4 by sample 30
      expect(out[35], closeTo(0.4, 0.01));
      // Follows modulated sustain up to 0.8 at sample 55
      expect(out[55], closeTo(0.8, 0.01));
      // Releases after sample 70 and reaches idle
      expect(out[75], lessThan(0.8));
      expect(out[100], equals(0.0));
      expect(processor.state, equals(AdsrState.idle));
    });

    test('compiles signal-modulated Adsr in AudioPipeline', () {
      final clock = Clock.bpm(120, pulseWidth: const .value(0.5));
      final sustainMod = clock.gate.mult(0.25);
      final adsr = Adsr(
        gate: clock.gate,
        attack: const .value(0.001),
        decay: const .value(0.001),
        sustain: .signal(sustainMod.outlet),
        release: const .value(0.01),
        curve: EnvelopeCurve.linear,
      );

      final context = const ProcessContext(sampleRate: 1000, vectorSize: 32);
      final pipeline = compilePipeline(root: adsr, context: context).pipeline!;
      pipeline.process();

      // After 1-sample attack + 1-sample decay, holds at sustain signal 0.25
      expect(pipeline.outputs[0][10], closeTo(0.25, 0.01));
    });

    test('linear release takes full release time when sustain < 1.0', () {
      const sampleRate = 1000;
      const vectorSize = 80;
      final context = const ProcessContext(
        sampleRate: sampleRate,
        vectorSize: vectorSize,
      );

      final dummy = Clock.bpm(120);
      final adsr = Adsr(
        gate: dummy.gate,
        attack: const .value(0.01), // 10 samples
        decay: const .value(0.01), // 10 samples
        sustain: const .value(0.5),
        release: const .value(0.04), // 40 samples
        curve: EnvelopeCurve.linear,
      );
      final processor = adsr.createProcessor();

      final gate = Float32List(vectorSize);
      for (int i = 0; i < 30; i++) {
        gate[i] = 1.0;
      }

      final outputs = [Float32List(vectorSize)];
      processor.process(context, [gate], outputs);

      final out = outputs[0];
      expect(out[29], closeTo(0.5, 0.01));
      // Halfway through 40-sample release (sample 30 + 20 = 50): ~0.25
      expect(out[50], closeTo(0.25, 0.02));
      // Near end of release (sample 68): still releasing
      expect(out[68], greaterThan(0.0));
      // At end of release (sample 70): idle at 0.0
      expect(out[70], equals(0.0));
      expect(processor.state, equals(AdsrState.idle));
    });

    test(
      'switching curve from exponential to linear mid-attack completes attack',
      () {
        const sampleRate = 1000;
        final dummy = Clock.bpm(120);
        final adsr = Adsr(
          gate: dummy.gate,
          attack: const .value(0.05), // 50 samples
          decay: const .value(0.02),
          sustain: const .value(0.5),
          release: const .value(0.02),
          curve: EnvelopeCurve.exponential,
        );
        final processor = adsr.createProcessor();

        // Block 1: 12 samples into exponential attack
        final gate1 = Float32List(12)..fillRange(0, 12, 1.0);
        final out1 = [Float32List(12)];
        processor.process(
          const ProcessContext(sampleRate: sampleRate, vectorSize: 12),
          [gate1],
          out1,
        );
        final midLevel = out1[0].last;
        expect(processor.state, equals(AdsrState.attack));
        expect(midLevel, greaterThan(0.0));
        expect(midLevel, lessThan(1.0));

        // Switch to linear mid-attack
        processor.update((
          attack: 0.05,
          decay: 0.02,
          sustain: 0.5,
          release: 0.02,
          curve: EnvelopeCurve.linear,
          interpTime: 0.02,
        ));

        // Block 2: continue holding gate; should rise past midLevel, peak at 1.0, and reach sustain
        final gate2 = Float32List(80)..fillRange(0, 80, 1.0);
        final out2 = [Float32List(80)];
        processor.process(
          const ProcessContext(sampleRate: sampleRate, vectorSize: 80),
          [gate2],
          out2,
        );

        expect(out2[0][0], greaterThan(midLevel));
        double peak = 0.0;
        for (final s in out2[0]) {
          if (s > peak) peak = s;
        }
        expect(peak, closeTo(1.0, 0.01));
        expect(processor.state, equals(AdsrState.sustain));
      },
    );

    test('smooths live sustain updates without hard jumps', () {
      const sampleRate = 1000;
      final dummy = Clock.bpm(120);
      final adsr = Adsr(
        gate: dummy.gate,
        attack: const .value(0.005),
        decay: const .value(0.005),
        sustain: const .value(0.2),
        release: const .value(0.02),
        curve: EnvelopeCurve.linear,
      );
      final processor = adsr.createProcessor();

      // Reach steady sustain at 0.2
      final gate1 = Float32List(24)..fillRange(0, 24, 1.0);
      final out1 = [Float32List(24)];
      processor.process(
        const ProcessContext(sampleRate: sampleRate, vectorSize: 24),
        [gate1],
        out1,
      );
      expect(processor.state, equals(AdsrState.sustain));
      expect(out1[0].last, closeTo(0.2, 0.001));

      // Jump sustain from 0.2 to 0.8 while holding gate
      processor.update((
        attack: 0.005,
        decay: 0.005,
        sustain: 0.8,
        release: 0.02,
        curve: EnvelopeCurve.linear,
        interpTime: 0.02,
      ));

      final gate2 = Float32List(40)..fillRange(0, 40, 1.0);
      final out2 = [Float32List(40)];
      processor.process(
        const ProcessContext(sampleRate: sampleRate, vectorSize: 40),
        [gate2],
        out2,
      );

      // Should glide smoothly rather than stepping straight to 0.8 on sample 0
      expect(out2[0][0], greaterThan(0.2));
      expect(out2[0][0], lessThan(0.5));
      expect(out2[0].last, closeTo(0.8, 0.01));
    });

    test('exponential decay and release finish at configured times', () {
      const sampleRate = 1000;
      const vectorSize = 120;
      final dummy = Clock.bpm(120);
      final adsr = Adsr(
        gate: dummy.gate,
        attack: const .value(0.01), // 10 samples
        decay: const .value(0.03), // 30 samples
        sustain: const .value(0.4),
        release: const .value(0.03), // 30 samples
        curve: EnvelopeCurve.exponential,
      );
      final processor = adsr.createProcessor();

      // Gate high for 60 samples (attack 0..9, decay 10..39, sustain 40..59),
      // then release from sample 60..89.
      final gate = Float32List(vectorSize);
      for (int i = 0; i < 60; i++) {
        gate[i] = 1.0;
      }
      final outputs = [Float32List(vectorSize)];
      processor.process(
        const ProcessContext(sampleRate: sampleRate, vectorSize: vectorSize),
        [gate],
        outputs,
      );

      final out = outputs[0];
      // Decay finishes around sample 40 (10 + 30)
      expect(out[41], closeTo(0.4, 0.005));
      // Release finishes around sample 90 (60 + 30)
      expect(out[85], greaterThan(0.0));
      expect(out[91], equals(0.0));
      expect(processor.state, equals(AdsrState.idle));
    });
  });
}
