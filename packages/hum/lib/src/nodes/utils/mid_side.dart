import 'dart:math' as math;
import 'dart:typed_data';

import 'package:hum/hum.dart';

/// Gain convention shared by [MidSideEncode] and [MidSideDecode].
///
/// Both nodes in a chain must use the same scaling for the encode -> decode
/// round trip to be an identity.
enum MidSideScaling {
  /// `M = (L + R) / 2`, `S = (L - R) / 2`; decode: `L = M + S`, `R = M - S`.
  ///
  /// `M` is the mono-compatible average, and neither `M` nor `S` can exceed the
  /// peak level of the input. A centred signal has the same level in `M` as in
  /// `L`/`R`, but total energy is 3 dB lower than the L/R pair.
  halved,

  /// `M = (L + R) / sqrt(2)`, `S = (L - R) / sqrt(2)`; decode with the same
  /// factor.
  ///
  /// Energy-preserving (an orthonormal rotation): processing M/S symmetrically
  /// leaves levels unchanged. `M` can reach `sqrt(2)` times the input peak.
  orthonormal;

  /// Gain applied to the sum/difference when encoding.
  double get encodeGain => switch (this) {
    .halved => 0.5,
    .orthonormal => math.sqrt1_2,
  };

  /// Gain applied to the sum/difference when decoding.
  double get decodeGain => switch (this) {
    .halved => 1.0,
    .orthonormal => math.sqrt1_2,
  };
}

/// Encodes a left/right stereo pair into mid/side.
///
/// Outputs [mid] (`outlets[0]`) and [side] (`outlets[1]`). See [MidSideScaling]
/// for the available gain conventions. Pair with [MidSideDecode] using the same
/// [scaling] to return to left/right.
///
/// - **`left`** / **`right`**: The stereo input pair.
/// - **`scaling`**: Gain convention. Must match the [MidSideDecode] used
///   downstream.
class MidSideEncode({
  required final Outlet left,
  required final Outlet right,
  final MidSideScaling scaling = .halved,
}) extends AudioNode<MidSideEncodeProcessor> {
  static const leftInlet = 0;
  static const rightInlet = 1;
  static const midOutlet = 0;
  static const sideOutlet = 1;

  Outlet get mid => outlets[midOutlet];
  Outlet get side => outlets[sideOutlet];

  @override
  List<Inlet> get inlets => [
    Inlet(node: this, index: leftInlet, source: left),
    Inlet(node: this, index: rightInlet, source: right),
  ];

  @override
  List<Outlet> get outlets => [
    Outlet(node: this, index: midOutlet),
    Outlet(node: this, index: sideOutlet),
  ];

  @override
  List<Object?> get fixedProps => [scaling];

  @override
  List<Object?> get dynamicProps => const [];

  @override
  MidSideEncodeProcessor createProcessor() =>
      MidSideEncodeProcessor(gain: scaling.encodeGain);

  @override
  Object get params => ();
}

/// Real-time processor for [MidSideEncode].
///
/// Stateless: `mid = (l + r) * gain`, `side = (l - r) * gain`. [gain] is fixed
/// at construction because [MidSideEncode.scaling] is a fixed prop (changing it
/// rebuilds the processor).
class MidSideEncodeProcessor({required final double gain})
    implements AudioProcessor {
  @override
  void update(Object params) {}

  @override
  void process(
    ProcessContext context,
    List<Float32List> inputs,
    List<Float32List> outputs,
  ) {
    final l = inputs[MidSideEncode.leftInlet];
    final r = inputs[MidSideEncode.rightInlet];
    final m = outputs[MidSideEncode.midOutlet];
    final s = outputs[MidSideEncode.sideOutlet];
    final g = gain;

    for (int i = 0; i < context.vectorSize; i++) {
      final a = l[i];
      final b = r[i];
      m[i] = (a + b) * g;
      s[i] = (a - b) * g;
    }
  }
}

/// Decodes a mid/side pair back into left/right.
///
/// Outputs [left] (`outlets[0]`) and [right] (`outlets[1]`). Use the same
/// [scaling] as the [MidSideEncode] that produced the inputs.
///
/// - **`mid`** / **`side`**: The mid/side input pair.
/// - **`scaling`**: Gain convention. Must match the [MidSideEncode] upstream.
class MidSideDecode({
  required final Outlet mid,
  required final Outlet side,
  final MidSideScaling scaling = .halved,
}) extends AudioNode<MidSideDecodeProcessor> {
  static const midInlet = 0;
  static const sideInlet = 1;
  static const leftOutlet = 0;
  static const rightOutlet = 1;

  Outlet get left => outlets[leftOutlet];
  Outlet get right => outlets[rightOutlet];

  @override
  List<Inlet> get inlets => [
    Inlet(node: this, index: midInlet, source: mid),
    Inlet(node: this, index: sideInlet, source: side),
  ];

  @override
  List<Outlet> get outlets => [
    Outlet(node: this, index: leftOutlet),
    Outlet(node: this, index: rightOutlet),
  ];

  @override
  List<Object?> get fixedProps => [scaling];

  @override
  List<Object?> get dynamicProps => const [];

  @override
  MidSideDecodeProcessor createProcessor() =>
      MidSideDecodeProcessor(gain: scaling.decodeGain);

  @override
  Object get params => ();
}

/// Real-time processor for [MidSideDecode].
///
/// Stateless: `left = (m + s) * gain`, `right = (m - s) * gain`. [gain] is
/// fixed at construction (see [MidSideEncodeProcessor]).
class MidSideDecodeProcessor({required final double gain})
    implements AudioProcessor {
  @override
  void update(Object params) {}

  @override
  void process(
    ProcessContext context,
    List<Float32List> inputs,
    List<Float32List> outputs,
  ) {
    final m = inputs[MidSideDecode.midInlet];
    final s = inputs[MidSideDecode.sideInlet];
    final l = outputs[MidSideDecode.leftOutlet];
    final r = outputs[MidSideDecode.rightOutlet];
    final g = gain;

    for (int i = 0; i < context.vectorSize; i++) {
      final a = m[i];
      final b = s[i];
      l[i] = (a + b) * g;
      r[i] = (a - b) * g;
    }
  }
}

extension MidSideOutletExtension on Outlet {
  /// Encodes this outlet (left) and [right] into mid/side.
  MidSideEncode midSideEncode({
    required Outlet right,
    MidSideScaling scaling = .halved,
  }) => MidSideEncode(left: this, right: right, scaling: scaling);

  /// Decodes this outlet (mid) and [side] into left/right.
  MidSideDecode midSideDecode({
    required Outlet side,
    MidSideScaling scaling = .halved,
  }) => MidSideDecode(mid: this, side: side, scaling: scaling);
}
