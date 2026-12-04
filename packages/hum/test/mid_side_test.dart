import 'dart:math' as math;
import 'dart:typed_data';

import 'package:hum/hum.dart';
import 'package:test/test.dart';

void main() {
  const vectorSize = 4;
  const context = ProcessContext(sampleRate: 44100, vectorSize: vectorSize);

  Float32List buf(List<double> v) => Float32List.fromList(v);

  group('MidSide', () {
    test('declares expected inlets and outlets', () {
      final l = SineOscillator(frequency: const .value(440));
      final r = SineOscillator(frequency: const .value(442));
      final enc = MidSideEncode(left: l.outlet, right: r.outlet);
      expect(enc.inlets.length, equals(2));
      expect(enc.inlets[MidSideEncode.leftInlet].source, equals(l.outlet));
      expect(enc.inlets[MidSideEncode.rightInlet].source, equals(r.outlet));
      expect(enc.outlets.length, equals(2));
      expect(enc.mid, equals(enc.outlets[0]));
      expect(enc.side, equals(enc.outlets[1]));

      final dec = MidSideDecode(mid: enc.mid, side: enc.side);
      expect(dec.inlets[MidSideDecode.midInlet].source, equals(enc.mid));
      expect(dec.inlets[MidSideDecode.sideInlet].source, equals(enc.side));
      expect(dec.left, equals(dec.outlets[0]));
      expect(dec.right, equals(dec.outlets[1]));
    });

    test('halved encode matches (L+R)/2 and (L-R)/2', () {
      final p = MidSideEncodeProcessor(gain: MidSideScaling.halved.encodeGain);
      final m = Float32List(vectorSize);
      final s = Float32List(vectorSize);
      p.process(
        context,
        [
          buf([1, 1, 0.5, 0]),
          buf([1, -1, -0.5, 0.5]),
        ],
        [m, s],
      );
      expect(m, equals([1.0, 0.0, 0.0, 0.25]));
      expect(s, equals([0.0, 1.0, 0.5, -0.25]));
    });

    test('orthonormal encode preserves energy', () {
      final p = MidSideEncodeProcessor(
        gain: MidSideScaling.orthonormal.encodeGain,
      );
      final l = buf([0.3, -0.8, 1.0, 0.0]);
      final r = buf([0.9, 0.1, -0.4, 0.0]);
      final m = Float32List(vectorSize);
      final s = Float32List(vectorSize);
      p.process(context, [l, r], [m, s]);
      for (int i = 0; i < vectorSize; i++) {
        expect(
          m[i] * m[i] + s[i] * s[i],
          closeTo(l[i] * l[i] + r[i] * r[i], 1e-6),
        );
      }
    });

    for (final scaling in MidSideScaling.values) {
      test('${scaling.name} encode -> decode round-trips', () {
        final enc = MidSideEncodeProcessor(gain: scaling.encodeGain);
        final dec = MidSideDecodeProcessor(gain: scaling.decodeGain);
        final l = buf([0.3, -0.8, 1.0, 0.0]);
        final r = buf([0.9, 0.1, -0.4, math.sqrt1_2]);
        final m = Float32List(vectorSize);
        final s = Float32List(vectorSize);
        final outL = Float32List(vectorSize);
        final outR = Float32List(vectorSize);
        enc.process(context, [l, r], [m, s]);
        dec.process(context, [m, s], [outL, outR]);
        for (int i = 0; i < vectorSize; i++) {
          expect(outL[i], closeTo(l[i], 1e-6));
          expect(outR[i], closeTo(r[i], 1e-6));
        }
      });
    }

    test('mono input yields zero side', () {
      final p = MidSideEncodeProcessor(gain: MidSideScaling.halved.encodeGain);
      final x = buf([0.1, 0.2, 0.3, 0.4]);
      final m = Float32List(vectorSize);
      final s = Float32List(vectorSize);
      p.process(context, [x, x], [m, s]);
      expect(m, equals(x));
      expect(s, equals([0.0, 0.0, 0.0, 0.0]));
    });

    test('scaling is a fixed prop; no dynamic props', () {
      final a = SineOscillator(frequency: const .value(1));
      final enc = MidSideEncode(
        left: a.outlet,
        right: a.outlet,
        scaling: .orthonormal,
      );
      expect(enc.fixedProps, equals([MidSideScaling.orthonormal]));
      expect(enc.dynamicProps, isEmpty);
    });
  });
}
