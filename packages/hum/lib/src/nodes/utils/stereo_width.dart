import 'dart:typed_data';

import 'package:hum/hum.dart';

// TODO: optional bass mono-maker (only widen content above a crossover
// frequency, i.e. high-pass the side signal). This needs per-sample filter
// state on S, so it belongs in the processor here rather than in the
// stateless MidSide nodes.

@pragma('vm:prefer-inline')
double _nonNegative(double v) => v < 0.0 ? 0.0 : v;

typedef StereoWidthParams = ({double? width, double interpTime});

/// Single-knob stereo width control for a left/right pair.
///
/// Equivalent to [MidSideEncode] -> scale the side signal by [width] ->
/// [MidSideDecode], but computed in one fused pass with no intermediate
/// buffers.
///
/// - **`width`**: Side scaling factor, clamped to `>= 0.0`. `0.0` collapses to
///   mono (L = R = (L + R) / 2), `1.0` leaves the signal unchanged, and values
///   above `1.0` widen the image (`2.0` doubles the side level). Can be a
///   static value (smoothed over [interpTime]) or an audio-rate signal.
/// - **`interpTime`**: Smoothing time in seconds for clickless changes to a
///   static [width].
///
/// Outputs [left] (`outlets[0]`) and [right] (`outlets[1]`).
class StereoWidth({
  required final Outlet left,
  required final Outlet right,
  final ControlParam<double> width = const .value(1.0),
  final double interpTime = 0.02,
}) extends AudioNode<StereoWidthProcessor> {
  static const leftInlet = 0;
  static const rightInlet = 1;
  static const widthInlet = 2;
  static const leftOutlet = 0;
  static const rightOutlet = 1;

  Outlet get outLeft => outlets[leftOutlet];
  Outlet get outRight => outlets[rightOutlet];

  @override
  List<Inlet> get inlets => [
    Inlet(node: this, index: leftInlet, source: left),
    Inlet(node: this, index: rightInlet, source: right),
    Inlet(node: this, index: widthInlet, source: width.outletOrNull),
  ];

  @override
  List<Outlet> get outlets => [
    Outlet(node: this, index: leftOutlet),
    Outlet(node: this, index: rightOutlet),
  ];

  @override
  StereoWidthProcessor createProcessor() => StereoWidthProcessor(
    width: width.valueOrNull,
    interpTime: interpTime,
  );

  @override
  StereoWidthParams get params =>
      (width: width.valueOrNull, interpTime: interpTime);

  @override
  List<AudioNodeError> get errors => [
    if (interpTime < 0.0)
      const AudioNodeParamError(
        param: 'interpTime',
        error: 'must be non-negative',
      ),
  ];

  @override
  List<Object?> get fixedProps => const [];

  @override
  List<Object?> get dynamicProps => [width, interpTime];
}

/// Real-time processor for [StereoWidth].
///
/// Stateless apart from the width smoother. With `w = width`, the M/S
/// round trip with side scaling simplifies algebraically (using the halved
/// convention, M = (L + R) / 2, S = (L - R) / 2 * w):
///
///     L' = M + S = L * (1 + w) / 2 + R * (1 - w) / 2
///     R' = M - S = L * (1 - w) / 2 + R * (1 + w) / 2
///
/// so each sample needs only two gains (`a = (1 + w) / 2`, `b = 1 - a`) and
/// four multiplies. Both outputs are computed from locals before either is
/// written, so it is safe if an output buffer aliases an input buffer.
///
/// [width] is `null` when driven by a signal (read from the width inlet).
/// Otherwise the static value is smoothed with [SmoothedValue]; once settled,
/// the gains are hoisted out of the loop.
class StereoWidthProcessor({
  var double? width = 1.0,
  var double interpTime = 0.02,
}) implements AudioProcessor {
  final SmoothedValue _widthSmoother = SmoothedValue(width ?? 1.0);

  @override
  void update(Object params) {
    final p = params as StereoWidthParams;
    final oldWidth = width;
    width = p.width;
    interpTime = p.interpTime;

    final newWidth = p.width;
    if (newWidth == null) return;
    if (oldWidth == null || interpTime <= 0.0) {
      _widthSmoother.snapTo(newWidth);
    } else {
      _widthSmoother.setTarget(newWidth);
    }
  }

  @override
  void process(
    ProcessContext context,
    List<Float32List> inputs,
    List<Float32List> outputs,
  ) {
    final inL = inputs[StereoWidth.leftInlet];
    final inR = inputs[StereoWidth.rightInlet];
    final outL = outputs[StereoWidth.leftOutlet];
    final outR = outputs[StereoWidth.rightOutlet];
    final length = context.vectorSize;

    if (width == null) {
      final widthBuf = inputs[StereoWidth.widthInlet];
      for (int i = 0; i < length; i++) {
        final a = 0.5 + 0.5 * _nonNegative(widthBuf[i]);
        final b = 1.0 - a;
        final l = inL[i];
        final r = inR[i];
        outL[i] = l * a + r * b;
        outR[i] = l * b + r * a;
      }
      return;
    }

    _widthSmoother.configure(
      sampleRate: context.sampleRate.toDouble(),
      rampTime: interpTime,
    );

    if (_widthSmoother.isSettled) {
      final a = 0.5 + 0.5 * _nonNegative(_widthSmoother.current);
      final b = 1.0 - a;
      for (int i = 0; i < length; i++) {
        final l = inL[i];
        final r = inR[i];
        outL[i] = l * a + r * b;
        outR[i] = l * b + r * a;
      }
    } else {
      for (int i = 0; i < length; i++) {
        final a = 0.5 + 0.5 * _nonNegative(_widthSmoother.next());
        final b = 1.0 - a;
        final l = inL[i];
        final r = inR[i];
        outL[i] = l * a + r * b;
        outR[i] = l * b + r * a;
      }
    }
  }
}
