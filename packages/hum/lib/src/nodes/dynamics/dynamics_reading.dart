import 'dart:typed_data';

import 'package:hum/hum.dart';

/// Gain-reduction and detector-peak telemetry reading emitted by dynamics
/// nodes ([Compressor], [Limiter], and [Expander] / [NoiseGate]).
///
/// Each reading summarizes the maximum gain reduction and peak detector level
/// observed over the window since the previous telemetry flush.
class const DynamicsReading({
  /// Maximum gain reduction applied since the previous flush, in dB (`>= 0.0`).
  required final double gainReductionDb,

  /// Maximum linear detector/input peak observed since the previous flush.
  required final double inputPeak,
}) {
  /// Decodes a standard 2-float telemetry slice (`[gainReductionDb, inputPeak]`).
  factory decode(Float32List data) =>
      DynamicsReading(gainReductionDb: data[0], inputPeak: data[1]);

  /// Maximum detector/input peak converted to dBFS.
  double get inputPeakDb => gainToDb(inputPeak);

  /// Whether any gain reduction occurred during this telemetry window.
  bool get isActive => gainReductionDb > 0.0;

  @override
  String toString() =>
      'DynamicsReading(gainReductionDb: ${gainReductionDb.toStringAsFixed(2)}, '
      'inputPeak: ${inputPeak.toStringAsFixed(4)})';
}
