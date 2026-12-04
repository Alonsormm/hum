import 'dart:math' as math;
import 'dart:typed_data';

import 'package:hum/hum.dart';
import 'package:test/test.dart';

const _sr = 48000;
const _block = 128;
const _context = ProcessContext(sampleRate: _sr, vectorSize: _block);

/// Audio EQ Cookbook (RBJ) magnitude in dB at [probe] Hz, used as the oracle.
double _rbjMagnitudeDb(
  BiquadMode mode,
  double f0,
  double q,
  double gainDb,
  double probe,
) {
  final w0 = 2 * math.pi * f0 / _sr;
  final c = math.cos(w0);
  final alpha = math.sin(w0) / (2 * q);
  final a = math.pow(10.0, gainDb / 40).toDouble();
  final s2a = 2 * math.sqrt(a) * alpha;

  late double b0, b1, b2, a0, a1, a2;
  switch (mode) {
    case .lowpass:
      b0 = (1 - c) / 2;
      b1 = 1 - c;
      b2 = (1 - c) / 2;
      a0 = 1 + alpha;
      a1 = -2 * c;
      a2 = 1 - alpha;
    case .highpass:
      b0 = (1 + c) / 2;
      b1 = -(1 + c);
      b2 = (1 + c) / 2;
      a0 = 1 + alpha;
      a1 = -2 * c;
      a2 = 1 - alpha;
    case .bandpass:
      b0 = alpha;
      b1 = 0;
      b2 = -alpha;
      a0 = 1 + alpha;
      a1 = -2 * c;
      a2 = 1 - alpha;
    case .notch:
      b0 = 1;
      b1 = -2 * c;
      b2 = 1;
      a0 = 1 + alpha;
      a1 = -2 * c;
      a2 = 1 - alpha;
    case .allpass:
      b0 = 1 - alpha;
      b1 = -2 * c;
      b2 = 1 + alpha;
      a0 = 1 + alpha;
      a1 = -2 * c;
      a2 = 1 - alpha;
    case .peaking:
      b0 = 1 + alpha * a;
      b1 = -2 * c;
      b2 = 1 - alpha * a;
      a0 = 1 + alpha / a;
      a1 = -2 * c;
      a2 = 1 - alpha / a;
    case .lowShelf:
      b0 = a * ((a + 1) - (a - 1) * c + s2a);
      b1 = 2 * a * ((a - 1) - (a + 1) * c);
      b2 = a * ((a + 1) - (a - 1) * c - s2a);
      a0 = (a + 1) + (a - 1) * c + s2a;
      a1 = -2 * ((a - 1) + (a + 1) * c);
      a2 = (a + 1) + (a - 1) * c - s2a;
    case .highShelf:
      b0 = a * ((a + 1) + (a - 1) * c + s2a);
      b1 = -2 * a * ((a - 1) + (a + 1) * c);
      b2 = a * ((a + 1) + (a - 1) * c - s2a);
      a0 = (a + 1) - (a - 1) * c + s2a;
      a1 = 2 * ((a - 1) - (a + 1) * c);
      a2 = (a + 1) - (a - 1) * c - s2a;
  }

  final w = 2 * math.pi * probe / _sr;
  double mag(double x0, double x1, double x2) {
    final re = x0 + x1 * math.cos(w) + x2 * math.cos(2 * w);
    final im = -x1 * math.sin(w) - x2 * math.sin(2 * w);
    return math.sqrt(re * re + im * im);
  }

  return 20 * math.log(mag(b0, b1, b2) / mag(a0, a1, a2)) / math.ln10;
}

/// Processes [input] through [proc] in blocks and returns the output of
/// channel 0. Optional per-sample buffers drive signal-modulated parameters.
Float32List _render(
  BiquadFilterProcessor proc,
  Float32List input, {
  Float32List? freq,
  Float32List? q,
  Float32List? gain,
}) {
  final out = Float32List(input.length);
  for (int s = 0; s < input.length; s += _block) {
    final inputs = [
      freq != null
          ? Float32List.sublistView(freq, s, s + _block)
          : Float32List(_block),
      q != null
          ? Float32List.sublistView(q, s, s + _block)
          : Float32List(_block),
      gain != null
          ? Float32List.sublistView(gain, s, s + _block)
          : Float32List(_block),
      Float32List.sublistView(input, s, s + _block),
    ];
    final outputs = [Float32List(_block)];
    proc.process(_context, inputs, outputs);
    out.setRange(s, s + _block, outputs[0]);
  }
  return out;
}

Float32List _impulse(int n) => Float32List(n)..[0] = 1.0;

/// Magnitude in dB of the impulse response [h] at [probe] Hz (direct DFT).
double _measureDb(Float32List h, double probe) {
  final w = 2 * math.pi * probe / _sr;
  double re = 0, im = 0;
  for (int n = 0; n < h.length; n++) {
    re += h[n] * math.cos(w * n);
    im -= h[n] * math.sin(w * n);
  }
  return 20 * math.log(math.sqrt(re * re + im * im)) / math.ln10;
}

BiquadFilterProcessor _proc(
  BiquadMode mode, {
  double f = 1000,
  double q = 0.7071,
  double gain = 0,
  int channels = 1,
  int updateInterval = 1,
}) => BiquadFilterProcessor(
  numChannels: channels,
  frequency: f,
  q: q,
  gainDb: gain,
  mode: mode,
  updateInterval: updateInterval,
);

void main() {
  group('BiquadFilter node', () {
    test('declares expected inlets and outlets', () {
      final l = SineOscillator(frequency: const .value(440));
      final r = SineOscillator(frequency: const .value(442));
      final mono = BiquadFilter.mono(input: l.outlet);
      expect(mono.inlets.length, equals(4));
      expect(
        mono.inlets[BiquadFilter.audioInletOffset].source,
        equals(l.outlet),
      );
      expect(mono.inlets[BiquadFilter.frequencyInlet].source, isNull);
      expect(mono.outlets.length, equals(1));

      final stereo = BiquadFilter.stereo(
        leftInput: l.outlet,
        rightInput: r.outlet,
      );
      expect(stereo.inlets.length, equals(5));
      expect(stereo.outlets.length, equals(2));
      expect(stereo.left, equals(stereo.outlets[0]));
      expect(stereo.right, equals(stereo.outlets[1]));
      expect(stereo.fixedProps, equals([2]));
      expect(stereo.errors, isEmpty);
    });

    test('signal params are connected to their inlets', () {
      final osc = SineOscillator(frequency: const .value(440));
      final lfo = SineOscillator(frequency: const .value(1));
      final node = osc.outlet.biquad(frequency: .signal(lfo.outlet));
      expect(
        node.inlets[BiquadFilter.frequencyInlet].source,
        equals(lfo.outlet),
      );
      expect(node.params.frequency, isNull);
    });

    test('validates parameters', () {
      final osc = SineOscillator(frequency: const .value(440));
      final bad = BiquadFilter(
        channels: [osc.outlet],
        frequency: const .value(-1),
        q: const .value(0),
        interpTime: -1,
        updateInterval: 0,
      );
      expect(bad.errors.length, equals(4));
      expect(BiquadFilter(channels: const []).errors, isNotEmpty);
    });

    test('extensions select the expected mode', () {
      final osc = SineOscillator(frequency: const .value(440));
      expect(
        osc.outlet.peaking(frequency: const .value(1000)).params.mode,
        equals(BiquadMode.peaking),
      );
      expect(
        osc.outlet.lowShelf(frequency: const .value(1000)).params.mode,
        equals(BiquadMode.lowShelf),
      );
      expect(
        osc.outlet.highShelf(frequency: const .value(1000)).params.mode,
        equals(BiquadMode.highShelf),
      );
    });
  });

  group('BiquadFilter frequency response vs RBJ cookbook', () {
    const probes = [50.0, 200.0, 500.0, 1000.0, 2000.0, 5000.0, 12000.0];
    const configs = [
      (f: 1000.0, q: 0.7071, gain: 6.0),
      (f: 1000.0, q: 2.0, gain: -9.0),
      (f: 300.0, q: 0.5, gain: 12.0),
      (f: 4000.0, q: 5.0, gain: 6.0),
    ];

    for (final mode in BiquadMode.values) {
      test('${mode.name} matches reference magnitude', () {
        for (final cfg in configs) {
          final h = _render(
            _proc(mode, f: cfg.f, q: cfg.q, gain: cfg.gain),
            _impulse(32768),
          );
          for (final probe in probes) {
            // A notch's null is -inf in theory; compare with a -60 dB floor.
            final expected = math.max(
              -60.0,
              _rbjMagnitudeDb(mode, cfg.f, cfg.q, cfg.gain, probe),
            );
            final actual = math.max(-60.0, _measureDb(h, probe));
            expect(
              actual,
              closeTo(expected, 0.05),
              reason: '$mode f=${cfg.f} q=${cfg.q} g=${cfg.gain} @ $probe Hz',
            );
          }
        }
      });
    }

    test('peaking hits gainDb at the centre and is transparent at 0 dB', () {
      final h = _render(
        _proc(.peaking, f: 1000, q: 1, gain: 9),
        _impulse(32768),
      );
      expect(_measureDb(h, 1000), closeTo(9.0, 0.05));
      final flat = _render(
        _proc(.peaking, f: 1000, q: 1, gain: 0),
        _impulse(4096),
      );
      for (int i = 0; i < flat.length; i++) {
        expect(flat[i], closeTo(i == 0 ? 1.0 : 0.0, 1e-6));
      }
    });

    test('shelves reach gainDb far from the corner', () {
      final low = _render(_proc(.lowShelf, f: 1000, gain: 12), _impulse(32768));
      expect(_measureDb(low, 20), closeTo(12.0, 0.2));
      expect(_measureDb(low, 20000), closeTo(0.0, 0.2));
      final high = _render(
        _proc(.highShelf, f: 1000, gain: 12),
        _impulse(32768),
      );
      expect(_measureDb(high, 20000), closeTo(12.0, 0.5));
      expect(_measureDb(high, 20), closeTo(0.0, 0.2));
    });

    test('allpass has unity magnitude everywhere', () {
      final h = _render(_proc(.allpass, f: 800, q: 3), _impulse(32768));
      for (final probe in probes) {
        expect(_measureDb(h, probe), closeTo(0.0, 0.02));
      }
    });
  });

  group('BiquadFilter processing paths', () {
    Float32List noise(int n) {
      final rng = math.Random(7);
      return Float32List.fromList(
        List.generate(n, (_) => rng.nextDouble() * 2 - 1),
      );
    }

    Float32List constant(int n, double v) =>
        Float32List.fromList(List.filled(n, v));

    test('signal-driven constant params match the static path', () {
      const n = 2048;
      final x = noise(n);
      for (final mode in BiquadMode.values) {
        final stat = _render(_proc(mode, f: 1500, q: 2, gain: 6), x);
        final dyn = BiquadFilterProcessor(
          numChannels: 1,
          frequency: null,
          q: null,
          gainDb: null,
          mode: mode,
        );
        final out = _render(
          dyn,
          x,
          freq: constant(n, 1500),
          q: constant(n, 2),
          gain: constant(n, 6),
        );
        for (int i = 0; i < n; i++) {
          expect(out[i], closeTo(stat[i], 1e-5), reason: '$mode @ $i');
        }
      }
    });

    test('updateInterval > 1 matches exact output for constant signals', () {
      const n = 2048;
      final x = noise(n);
      BiquadFilterProcessor make(int interval) => BiquadFilterProcessor(
        numChannels: 1,
        frequency: null,
        q: 1.0,
        gainDb: 4.0,
        mode: .peaking,
        updateInterval: interval,
      );
      final f = constant(n, 2500);
      final a = _render(make(1), x, freq: f);
      final b = _render(make(16), x, freq: f);
      for (int i = 0; i < n; i++) {
        expect(b[i], closeTo(a[i], 1e-6));
      }
    });

    test(
      'static params glide to the new target, then match the static path',
      () {
        final p = _proc(.lowpass, f: 200);
        final x = noise(16384);
        _render(p, x.sublist(0, 1024)); // settle
        p.update((
          frequency: 5000.0,
          q: 0.7071,
          gainDb: 0.0,
          mode: BiquadMode.lowpass,
          interpTime: 0.02,
          updateInterval: 1,
        ));
        final x2 = noise(16384);
        final glided = _render(p, x2);
        final ref = _render(_proc(.lowpass, f: 5000), x2);
        // After the glide (20 ms << 340 ms) the tails agree once transients decay.
        for (int i = 12000; i < 16384; i++) {
          expect(glided[i], closeTo(ref[i], 1e-4));
        }
      },
    );

    test('stereo channels are filtered independently with shared params', () {
      final p = _proc(.lowpass, f: 800, channels: 2);
      final left = noise(512);
      final right = Float32List(512);
      final outL = Float32List(512);
      final outR = Float32List(512);
      for (int s = 0; s < 512; s += _block) {
        final outs = [Float32List(_block), Float32List(_block)];
        p.process(
          _context,
          [
            Float32List(_block),
            Float32List(_block),
            Float32List(_block),
            Float32List.sublistView(left, s, s + _block),
            Float32List.sublistView(right, s, s + _block),
          ],
          outs,
        );
        outL.setRange(s, s + _block, outs[0]);
        outR.setRange(s, s + _block, outs[1]);
      }
      expect(outR.every((v) => v == 0.0), isTrue);
      final mono = _render(_proc(.lowpass, f: 800), left);
      for (int i = 0; i < 512; i++) {
        expect(outL[i], equals(mono[i]));
      }
    });

    test('changing mode at runtime keeps output finite', () {
      final p = _proc(.lowpass, f: 1000, q: 4);
      final x = noise(4096);
      for (final mode in BiquadMode.values) {
        p.update((
          frequency: 1000.0,
          q: 4.0,
          gainDb: 6.0,
          mode: mode,
          interpTime: 0.02,
          updateInterval: 1,
        ));
        final out = _render(p, x);
        expect(out.every((v) => v.isFinite), isTrue, reason: '$mode');
      }
    });

    test('stays finite under extreme modulation and clamps bad values', () {
      const n = 8192;
      final rng = math.Random(3);
      Float32List wild(double lo, double hi) => Float32List.fromList(
        List.generate(n, (_) => lo + rng.nextDouble() * (hi - lo)),
      );
      for (final mode in BiquadMode.values) {
        final p = BiquadFilterProcessor(
          numChannels: 1,
          frequency: null,
          q: null,
          gainDb: null,
          mode: mode,
          updateInterval: 4,
        );
        final out = _render(
          p,
          noise(n),
          freq: wild(-100, 40000),
          q: wild(-5, 500),
          gain: wild(-200, 200),
        );
        expect(out.every((v) => v.isFinite), isTrue, reason: '$mode');
        expect(out.every((v) => v.abs() < 1e6), isTrue, reason: '$mode');
      }
    });
  });
}
