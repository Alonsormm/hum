import 'dart:math' as math;
import 'dart:typed_data';

import 'package:hum/hum.dart';
import 'package:test/test.dart';

List<Float32List> _envInputs(
  Float32List inL, {
  Float32List? inR,
  Float32List? attack,
  Float32List? release,
}) => [
  attack ?? Float32List(0),
  release ?? Float32List(0),
  inL,
  ?inR,
];

void main() {
  group('EnvelopeFollower node topology & declarations', () {
    test(
      'declares expected inlets and single CV outlet for mono and stereo',
      () {
        final oscA = SineOscillator(frequency: const .value(440));
        final oscB = SineOscillator(frequency: const .value(880));

        final mono = EnvelopeFollower.mono(oscA.outlet);
        expect(mono.numChannels, equals(1));
        expect(mono.inlets.length, equals(3)); // attack + release + 1 audio
        expect(
          mono.inlets[EnvelopeFollower.attackInlet].index,
          equals(EnvelopeFollower.attackInlet),
        );
        expect(
          mono.inlets[EnvelopeFollower.releaseInlet].index,
          equals(EnvelopeFollower.releaseInlet),
        );
        expect(
          mono.inlets[EnvelopeFollower.audioInletOffset].source,
          equals(oscA.outlet),
        );
        expect(mono.outlets.length, equals(1));
        expect(mono.outlet, equals(mono.outlets.first));

        final stereo = EnvelopeFollower.stereo(oscA.outlet, oscB.outlet);
        expect(stereo.numChannels, equals(2));
        expect(stereo.inlets.length, equals(4)); // attack + release + 2 audio
        expect(stereo.outlets.length, equals(1));
      },
    );

    test('extensions create mono follower and unipolar [0, 1] mapRange', () {
      final osc = SineOscillator(frequency: const .value(220));
      final env = osc.outlet.envelopeFollower(
        attack: const .value(0.01),
        release: const .value(0.2),
        mode: .rms,
      );
      expect(env.attack.valueOrNull, equals(0.01));
      expect(env.release.valueOrNull, equals(0.2));
      expect(env.mode, equals(EnvelopeDetectionMode.rms));

      final mapped = env.mapRange(200.0, 2000.0);
      expect(mapped.inLow.valueOrNull, equals(0.0));
      expect(mapped.inHigh.valueOrNull, equals(1.0));
      expect(mapped.outLow.valueOrNull, equals(200.0));
      expect(mapped.outHigh.valueOrNull, equals(2000.0));
    });

    test('validates parameter constraints in errors list', () {
      final osc = SineOscillator(frequency: const .value(440));

      expect(EnvelopeFollower.mono(osc.outlet).errors, isEmpty);
      expect(EnvelopeFollower(channels: const []).errors, isNotEmpty);
      expect(
        EnvelopeFollower.mono(
          osc.outlet,
          attack: const .value(-0.001),
        ).errors,
        isNotEmpty,
      );
      expect(
        EnvelopeFollower.mono(
          osc.outlet,
          release: const .value(-0.001),
        ).errors,
        isNotEmpty,
      );
    });

    test('canUpdate updates attack, release, and mode in-place', () {
      final osc = SineOscillator(frequency: const .value(440));
      final a = EnvelopeFollower.mono(osc.outlet, mode: .peak);
      final b = EnvelopeFollower.mono(
        osc.outlet,
        attack: const .value(0.02),
        release: const .value(0.3),
        mode: .rms,
      );

      expect(a.canUpdate(b), isTrue);
      expect(a.needsUpdate(b), isTrue);
    });
  });

  group('EnvelopeFollowerProcessor DSP behavior', () {
    test('peak mode rectifies bipolar signals with zero-time tracking', () {
      const context = ProcessContext(sampleRate: 48000, vectorSize: 8);
      final proc = EnvelopeFollowerProcessor(
        numChannels: 1,
        attack: 0.0,
        release: 0.0,
        mode: .peak,
      );

      final inp = Float32List.fromList([
        0.0,
        0.5,
        -0.8,
        0.2,
        -0.9,
        0.0,
        -0.1,
        0.4,
      ]);
      final out = Float32List(8);
      proc.process(context, _envInputs(inp), [out]);

      for (int i = 0; i < 8; i++) {
        expect(out[i], closeTo(inp[i].abs(), 1e-6));
      }
      expect(proc.currentLevel, closeTo(0.4, 1e-6));
    });

    test('asymmetric attack and release ballistics smooth rise and fall', () {
      const context = ProcessContext(sampleRate: 1000, vectorSize: 32);
      // 5 ms attack (~5 samples), 50 ms release (~50 samples).
      final proc = EnvelopeFollowerProcessor(
        numChannels: 1,
        attack: 0.005,
        release: 0.050,
        mode: .peak,
      );

      // Step up to 1.0 for 16 samples, then drop to 0.0 for 16 samples.
      final inp = Float32List(32);
      for (int i = 0; i < 16; i++) {
        inp[i] = 1.0;
      }
      final out = Float32List(32);
      proc.process(context, _envInputs(inp), [out]);

      // After 5 ms attack (index 4), level should be ~1 - exp(-1) = ~0.632+.
      expect(out[4], greaterThan(0.6));
      // By index 15 (16 ms > 3 * attack), level is close to 1.0.
      expect(out[15], greaterThan(0.95));

      // Release is much slower: 16 ms after drop, envelope is still > 0.7.
      expect(out[31], greaterThan(0.65));
      expect(out[31], lessThan(out[15]));
    });

    test('stereo peak mode tracks linked max across channels', () {
      const context = ProcessContext(sampleRate: 48000, vectorSize: 8);
      final proc = EnvelopeFollowerProcessor(
        numChannels: 2,
        attack: 0.0,
        release: 0.0,
        mode: .peak,
      );

      final inL = Float32List.fromList([
        0.1,
        -0.7,
        0.2,
        0.0,
        0.3,
        0.0,
        0.0,
        0.0,
      ]);
      final inR = Float32List.fromList([
        0.4,
        0.2,
        -0.9,
        0.5,
        0.1,
        0.0,
        0.0,
        0.0,
      ]);
      final out = Float32List(8);

      proc.process(context, _envInputs(inL, inR: inR), [out]);

      expect(out[0], closeTo(0.4, 1e-6));
      expect(out[1], closeTo(0.7, 1e-6));
      expect(out[2], closeTo(0.9, 1e-6));
      expect(out[3], closeTo(0.5, 1e-6));
      expect(out[4], closeTo(0.3, 1e-6));
    });

    test('RMS mode converges to A / sqrt(2) for steady sine wave', () {
      const sampleRate = 48000;
      const vectorSize = 64;
      const context = ProcessContext(
        sampleRate: sampleRate,
        vectorSize: vectorSize,
      );

      final proc = EnvelopeFollowerProcessor(
        numChannels: 1,
        attack: 0.05,
        release: 0.05,
        mode: .rms,
      );

      const freq = 440.0;
      const amp = 0.8;
      final inp = Float32List(vectorSize);
      final out = Float32List(vectorSize);

      // Run ~0.5 seconds (375 blocks) to let RMS smoother settle.
      int sampleIdx = 0;
      for (int b = 0; b < 375; b++) {
        for (int i = 0; i < vectorSize; i++) {
          inp[i] =
              amp * math.sin(2.0 * math.pi * freq * sampleIdx / sampleRate);
          sampleIdx++;
        }
        proc.process(context, _envInputs(inp), [out]);
      }

      expect(out.last, closeTo(amp / math.sqrt2, 0.02));
    });

    test('RMS mode averages power across stereo channels', () {
      const context = ProcessContext(sampleRate: 48000, vectorSize: 8);
      final proc = EnvelopeFollowerProcessor(
        numChannels: 2,
        attack: 0.0,
        release: 0.0,
        mode: .rms,
      );

      // L = 0.8, R = 0.0 -> mean square = 0.64 / 2 = 0.32 -> sqrt(0.32) ~= 0.5657.
      final inL = Float32List(8)..fillRange(0, 8, 0.8);
      final inR = Float32List(8);
      final out = Float32List(8);
      proc.process(context, _envInputs(inL, inR: inR), [out]);

      expect(out[0], closeTo(math.sqrt(0.32), 1e-5));
    });

    test('live mode switch preserves continuous envelope level', () {
      const context = ProcessContext(sampleRate: 48000, vectorSize: 8);
      final proc = EnvelopeFollowerProcessor(
        numChannels: 1,
        attack: 0.0,
        release: 1.0,
        mode: .peak,
      );

      final inp = Float32List(8)..fillRange(0, 8, 0.5);
      final out = Float32List(8);
      proc.process(context, _envInputs(inp), [out]);
      expect(out.last, closeTo(0.5, 1e-6));

      proc.update((attack: 0.0, release: 1.0, mode: EnvelopeDetectionMode.rms));
      proc.process(context, _envInputs(inp), [out]);
      expect(out.last, closeTo(0.5, 1e-6));
    });

    test('supports audio-rate attack and release CV inlets', () {
      const context = ProcessContext(sampleRate: 1000, vectorSize: 16);
      final proc = EnvelopeFollowerProcessor(
        numChannels: 1,
        attack: null,
        release: null,
        mode: .peak,
      );

      final inp = Float32List(16)..fillRange(0, 16, 1.0);
      final att = Float32List(16)..fillRange(0, 16, 0.0); // instant attack
      final rel = Float32List(16)..fillRange(0, 16, 0.1);
      final out = Float32List(16);

      proc.process(
        context,
        _envInputs(inp, attack: att, release: rel),
        [out],
      );
      expect(out[0], closeTo(1.0, 1e-6));
    });

    test('sanitizes non-finite samples without poisoning envelope state', () {
      const context = ProcessContext(sampleRate: 48000, vectorSize: 8);
      final proc = EnvelopeFollowerProcessor(
        numChannels: 1,
        attack: 0.0,
        release: 0.01,
        mode: .peak,
      );

      final bad = Float32List.fromList([
        0.5,
        double.nan,
        double.infinity,
        double.negativeInfinity,
        0.5,
        0.5,
        0.5,
        0.5,
      ]);
      final out = Float32List(8);
      proc.process(context, _envInputs(bad), [out]);

      for (final s in out) {
        expect(s.isFinite, isTrue);
      }
      expect(out.last, closeTo(0.5, 1e-5));
    });
  });

  group('EnvelopeFollower SyncAudioHost & telemetry integration', () {
    test(
      'modulates downstream node via auto-wah patch and emits telemetry',
      () async {
        const context = ProcessContext(sampleRate: 48000, vectorSize: 64);
        final host = SyncAudioHost(
          context: context,
          telemetryInterval: const Duration(milliseconds: 10),
        );

        final osc = SineOscillator(frequency: const .value(220.0));
        final amp = Mult.mono(
          input: osc.outlet,
          value: const .value(0.8),
          interpTime: 0.0,
        );
        final env = amp.outlet.envelopeFollower(
          attack: const .value(0.0002),
          release: const .value(0.020),
        );
        final filter = SvfFilter(
          input: amp.outlet,
          cutoff: .signal(env.mapRange(300.0, 3000.0).outlet),
        );
        expect(host.setGraph(root: Out.mono(filter.lowpass)), isEmpty);

        final channel = host.telemetryOf(env)!;
        final readings = <double>[];
        final sub = channel.stream.listen(readings.add);

        await host.renderBlocks(40);
        await Future<void>.delayed(Duration.zero);

        expect(readings, isNotEmpty);
        expect(readings.last, closeTo(0.8, 0.05));

        // Drop signal to silence -> settles to 0.0 and stops emitting idle frames.
        host.update(
          amp,
          Mult.mono(
            input: osc.outlet,
            value: const .value(0.0),
            interpTime: 0.0,
          ).params,
        );
        await host.renderBlocks(260);
        await Future<void>.delayed(Duration.zero);

        expect(channel.latest, equals(0.0));
        final countAtSilence = readings.length;

        await host.renderBlocks(60);
        await Future<void>.delayed(Duration.zero);
        expect(readings.length, equals(countAtSilence));

        await sub.cancel();
        await host.dispose();
      },
    );
  });
}
