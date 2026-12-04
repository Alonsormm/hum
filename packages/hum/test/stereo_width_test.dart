import 'dart:typed_data';

import 'package:hum/hum.dart';
import 'package:test/test.dart';

void main() {
  const vectorSize = 4;
  const context = ProcessContext(sampleRate: 44100, vectorSize: vectorSize);

  Float32List buf(List<double> v) => Float32List.fromList(v);

  /// Runs a processor with a static width, settled (no smoothing).
  (Float32List, Float32List) run(double width, Float32List l, Float32List r) {
    final p = StereoWidthProcessor(width: width);
    final outL = Float32List(vectorSize);
    final outR = Float32List(vectorSize);
    p.process(context, [l, r, Float32List(vectorSize)], [outL, outR]);
    return (outL, outR);
  }

  group('StereoWidth', () {
    test('declares expected inlets and outlets', () {
      final l = SineOscillator(frequency: const .value(440));
      final r = SineOscillator(frequency: const .value(442));
      final node = StereoWidth(left: l.outlet, right: r.outlet);
      expect(node.inlets.length, equals(3));
      expect(node.inlets[StereoWidth.leftInlet].source, equals(l.outlet));
      expect(node.inlets[StereoWidth.rightInlet].source, equals(r.outlet));
      expect(node.inlets[StereoWidth.widthInlet].source, isNull);
      expect(node.outlets.length, equals(2));
      expect(node.errors, isEmpty);
    });

    test('rejects negative interpTime', () {
      final l = SineOscillator(frequency: const .value(440));
      final node = StereoWidth(
        left: l.outlet,
        right: l.outlet,
        interpTime: -1,
      );
      expect(node.errors, isNotEmpty);
    });

    test('width 1.0 is identity', () {
      final l = buf([0.3, -0.8, 1.0, 0.0]);
      final r = buf([0.9, 0.1, -0.4, 0.5]);
      final (outL, outR) = run(1.0, l, r);
      expect(outL, equals(l));
      expect(outR, equals(r));
    });

    test('width 0.0 collapses to mono average', () {
      final l = buf([1.0, -1.0, 0.5, 0.0]);
      final r = buf([0.0, 1.0, 0.5, 1.0]);
      final (outL, outR) = run(0.0, l, r);
      expect(outL, equals([0.5, 0.0, 0.5, 0.5]));
      expect(outR, equals(outL));
    });

    test('width 2.0 doubles the side signal and keeps mid', () {
      final l = buf([1.0, 0.2, 0.0, 0.5]);
      final r = buf([0.0, 0.2, 0.0, -0.5]);
      final (outL, outR) = run(2.0, l, r);
      for (int i = 0; i < vectorSize; i++) {
        final mid = (l[i] + r[i]) / 2;
        final side = (l[i] - r[i]) / 2;
        expect(outL[i], closeTo(mid + 2 * side, 1e-6));
        expect(outR[i], closeTo(mid - 2 * side, 1e-6));
      }
    });

    test('matches MidSideEncode -> scale side -> MidSideDecode', () {
      final enc = MidSideEncodeProcessor(
        gain: MidSideScaling.halved.encodeGain,
      );
      final dec = MidSideDecodeProcessor(
        gain: MidSideScaling.halved.decodeGain,
      );
      final l = buf([0.3, -0.8, 1.0, 0.0]);
      final r = buf([0.9, 0.1, -0.4, 0.5]);
      final m = Float32List(vectorSize);
      final s = Float32List(vectorSize);
      enc.process(context, [l, r], [m, s]);
      for (int i = 0; i < vectorSize; i++) {
        s[i] *= 1.5;
      }
      final refL = Float32List(vectorSize);
      final refR = Float32List(vectorSize);
      dec.process(context, [m, s], [refL, refR]);

      final (outL, outR) = run(1.5, l, r);
      for (int i = 0; i < vectorSize; i++) {
        expect(outL[i], closeTo(refL[i], 1e-6));
        expect(outR[i], closeTo(refR[i], 1e-6));
      }
    });

    test('negative width is clamped to mono', () {
      final l = buf([1.0, 0.0, 0.0, 0.0]);
      final r = buf([0.0, 0.0, 0.0, 0.0]);
      final (outL, outR) = run(-3.0, l, r);
      expect(outL[0], equals(0.5));
      expect(outR[0], equals(0.5));
    });

    test('signal-modulated width reads the width inlet per sample', () {
      final p = StereoWidthProcessor(width: null);
      final l = buf([1.0, 1.0, 1.0, 1.0]);
      final r = buf([0.0, 0.0, 0.0, 0.0]);
      final w = buf([0.0, 1.0, 2.0, -1.0]);
      final outL = Float32List(vectorSize);
      final outR = Float32List(vectorSize);
      p.process(context, [l, r, w], [outL, outR]);
      expect(outL, equals([0.5, 1.0, 1.5, 0.5]));
      expect(outR, equals([0.5, 0.0, -0.5, 0.5]));
    });

    test('glides to a new static width when interpTime > 0', () {
      final p = StereoWidthProcessor(width: 1.0, interpTime: 0.02);
      p.update((width: 0.0, interpTime: 0.02));
      final l = buf([1.0, 1.0, 1.0, 1.0]);
      final r = buf([0.0, 0.0, 0.0, 0.0]);
      final outL = Float32List(vectorSize);
      final outR = Float32List(vectorSize);
      p.process(context, [l, r, Float32List(vectorSize)], [outL, outR]);
      // Starts near 1.0 (full left) and moves monotonically towards 0.5.
      expect(outL[0], greaterThan(0.9));
      for (int i = 1; i < vectorSize; i++) {
        expect(outL[i], lessThan(outL[i - 1]));
        expect(outL[i], greaterThan(0.5));
      }
    });
  });
}
