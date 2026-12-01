import 'dart:typed_data';

import 'package:hum/hum.dart';

typedef ClockParams = ({double? frequency, double? pulseWidth});

/// Phase and pulse-counter telemetry reading emitted by [Clock].
class const ClockReading({
  /// Normalized cycle phase in `[0.0, 1.0)` at the end of the telemetry window.
  required final double phase,

  /// Total number of clock trigger pulses emitted since playback began.
  required final int tickCount,

  /// Whether the clock gate output was high (`phase < pulseWidth`) at the end
  /// of the telemetry window.
  required final bool isHigh,
}) {
  @override
  String toString() =>
      'ClockReading(phase: ${phase.toStringAsFixed(3)}, '
      'tickCount: $tickCount, isHigh: $isHigh)';
}

/// An unipolar (0.0 or 1.0) pulse oscillator designed for rhythmic clocking,
/// metronome pulses, and gate generation.
///
/// Unlike [SquareOscillator], [Clock] produces non-bandlimited sharp digital
/// edges (no PolyBLEP smoothing) to ensure zero-crossing edge detectors and
/// [Adsr] trigger on exact single samples.
class Clock({
  final ControlParam<double> frequency = const .value(2.0),
  final ControlParam<double> pulseWidth = const .value(0.5),
}) extends AudioNode<ClockProcessor> with TelemetryNode<ClockReading> {
  /// Convenience factory configuring clock frequency from musical beats-per-minute (BPM).
  ///
  /// For example, 120 BPM corresponds to 2.0 Hz.
  factory bpm(
    double bpm, {
    ControlParam<double> pulseWidth = const .value(0.5),
  }) => Clock(
    frequency: .value(bpm / 60.0),
    pulseWidth: pulseWidth,
  );

  static const freqInlet = 0;
  static const pulseWidthInlet = 1;

  static const gateOutlet = 0;
  static const triggerOutlet = 1;

  @override
  List<Inlet> get inlets => [
    Inlet(node: this, index: freqInlet, source: frequency.outletOrNull),
    Inlet(node: this, index: pulseWidthInlet, source: pulseWidth.outletOrNull),
  ];

  @override
  List<Outlet> get outlets => [
    Outlet(node: this, index: gateOutlet),
    Outlet(node: this, index: triggerOutlet),
  ];

  /// Unipolar gate signal (1.0 for the duration of [pulseWidth], 0.0 otherwise).
  Outlet get gate => outlets[gateOutlet];

  /// A single-sample 1.0 impulse on the exact sample where each cycle begins.
  Outlet get trigger => outlets[triggerOutlet];

  @override
  List<Object?> get fixedProps => const [];

  @override
  List<Object?> get dynamicProps => [frequency, pulseWidth];

  @override
  ClockProcessor createProcessor() => ClockProcessor(
    frequency: frequency.valueOrNull,
    pulseWidth: pulseWidth.valueOrNull,
  );

  @override
  ClockParams get params => (
    frequency: frequency.valueOrNull,
    pulseWidth: pulseWidth.valueOrNull,
  );

  @override
  ClockReading decodeTelemetry(Float32List data) => ClockReading(
    phase: data[0],
    tickCount: data[1].round(),
    isHigh: data[2] >= 0.5,
  );
}

class ClockProcessor({
  /// In hertz. If null, driven by audio inlet.
  required var double? frequency,

  /// Duty cycle (0.0 to 1.0). If null, driven by audio inlet.
  var double? pulseWidth,
}) implements TelemetryProcessor {
  /// 0.0 to 1.0 normalised phase.
  double _phase = 0.0;

  /// Whether the next sample should emit a trigger impulse.
  bool _willTrigger = true;

  int _tickCount = 0;
  bool _isHigh = false;
  bool _telemetryDirty = false;

  /// Total number of clock trigger pulses emitted so far.
  int get tickCount => _tickCount;

  @override
  int get telemetryLength => 3;

  @override
  void update(Object params) {
    final p = params as ClockParams;
    frequency = p.frequency;
    pulseWidth = p.pulseWidth;
  }

  @override
  void process(
    ProcessContext context,
    List<Float32List> inputs,
    List<Float32List> outputs,
  ) {
    final gateOut = outputs[Clock.gateOutlet];
    final triggerOut = outputs[Clock.triggerOutlet];
    final sampleRate = context.sampleRate;
    double phase = _phase;
    bool willTrigger = _willTrigger;
    int tickCount = _tickCount;
    bool lastHigh = _isHigh;

    final bool hasSignalFreq = frequency == null && inputs.isNotEmpty;
    final bool hasSignalWidth =
        pulseWidth == null && inputs.length > Clock.pulseWidthInlet;

    final freqBuffer = hasSignalFreq ? inputs[Clock.freqInlet] : null;
    final widthBuffer = hasSignalWidth ? inputs[Clock.pulseWidthInlet] : null;

    final double staticFreq = frequency ?? 2.0;
    final double staticWidth = (pulseWidth ?? 0.5).fastClamp(0.0, 1.0);
    final double fallbackInc = staticFreq / sampleRate;

    if (!hasSignalFreq && !hasSignalWidth) {
      final double phaseIncrement = fallbackInc;

      for (int i = 0; i < gateOut.length; i++) {
        lastHigh = phase < staticWidth;
        gateOut[i] = lastHigh ? 1.0 : 0.0;
        if (willTrigger) {
          triggerOut[i] = 1.0;
          tickCount++;
        } else {
          triggerOut[i] = 0.0;
        }

        phase += phaseIncrement;
        // account for floating point precision drift
        if (phase >= 1.0 - 1e-9) {
          phase = (phase >= 1.0) ? phase - 1.0 : 0.0;
          willTrigger = true;
        } else {
          willTrigger = false;
        }
      }
    } else {
      for (int i = 0; i < gateOut.length; i++) {
        final double threshold = hasSignalWidth
            ? widthBuffer![i].fastClamp(0.0, 1.0)
            : staticWidth;
        final double inc = hasSignalFreq
            ? (freqBuffer![i] / sampleRate)
            : fallbackInc;

        lastHigh = phase < threshold;
        gateOut[i] = lastHigh ? 1.0 : 0.0;
        if (willTrigger) {
          triggerOut[i] = 1.0;
          tickCount++;
        } else {
          triggerOut[i] = 0.0;
        }

        phase += inc;
        // account for floating point precision drift
        if (phase >= 1.0 - 1e-9) {
          phase = (phase >= 1.0) ? phase - 1.0 : 0.0;
          willTrigger = true;
        } else {
          willTrigger = false;
        }
      }
    }

    if (gateOut.isNotEmpty &&
        (phase != _phase || tickCount != _tickCount || lastHigh != _isHigh)) {
      _telemetryDirty = true;
    }

    _phase = phase;
    _willTrigger = willTrigger;
    _tickCount = tickCount;
    _isHigh = lastHigh;
  }

  @override
  bool writeTelemetry(Float32List out, int offset) {
    if (!_telemetryDirty) return false;
    _telemetryDirty = false;

    out[offset] = _phase;
    out[offset + 1] = _tickCount.toDouble();
    out[offset + 2] = _isHigh ? 1.0 : 0.0;
    return true;
  }
}
