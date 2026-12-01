import 'dart:math' as math;
import 'dart:typed_data';

import 'package:hum/hum.dart';

// TODO: consider whether this should be combined with Compressor
// Currently the difference is limiter uses linear gain internally while
// compressor uses dB.

/// Parameter bag for updating a [LimiterProcessor] in-place.
typedef LimiterParams = ({
  double? ceiling,
  double? release,
  double? inputGain,
});

/// Gain-reduction and input-peak telemetry reading emitted by [Limiter].
///
/// Each reading summarizes the maximum gain reduction and peak input level
/// observed over the window since the previous telemetry flush.
class const LimiterReading({
  /// Maximum gain reduction applied since the previous flush, in dB (`>= 0.0`).
  required final double gainReductionDb,

  /// Maximum linear input peak (post-[Limiter.inputGain]) observed since the
  /// previous flush.
  required final double inputPeak,
}) {
  /// Maximum input peak converted to dBFS.
  double get inputPeakDb => gainToDb(inputPeak);

  /// Whether any limiting occurred during this telemetry window.
  bool get isLimiting => gainReductionDb > 0.0;

  @override
  String toString() =>
      'LimiterReading(gainReductionDb: ${gainReductionDb.toStringAsFixed(2)}, '
      'inputPeak: ${inputPeak.toStringAsFixed(4)})';
}

/// A stereo/multi-channel linked lookahead brickwall peak limiter.
///
/// Guarantees that output samples never exceed [ceiling] (in dBFS) once the
/// signal passes through the [lookahead] window, while smoothing gain attack
/// over [lookahead] seconds to avoid transient clipping or distortion:
///
/// 1. **Input Trim & Linked Peak Detection**: Applies [inputGain] (dB) and
///    measures the maximum absolute peak across all linked [channels]
///    (sanitizing any non-finite inputs to `0.0`).
/// 2. **Lookahead Sliding-Window Peak**: Delays audio by [lookahead] seconds
///    while tracking the maximum upcoming peak in the `[n - L, n]` window via
///    an $O(1)$ monotonic deque.
/// 3. **Release Envelope & Lookahead Smoothing**: Tracks required attenuation
///    with instant attack on the lookahead envelope and 1-pole exponential
///    [release], then averages across the lookahead window (`L + 1` samples) so
///    gain ramps down smoothly *before* a transient exits the delay line.
/// 4. **Safety Guard & Gain-Reduction Telemetry**: Clamps any residual dynamic
///    overshoot (e.g. from automated downward [ceiling] changes) and reports
///    windowed [LimiterReading] snapshots via [TelemetryNode].
///
/// Set [lookahead] to `0.0` for zero-latency instant brickwall limiting.
class Limiter({
  required final List<Outlet> channels,
  final ControlParam<double> ceiling = const .value(-0.3),
  final ControlParam<double> release = const .value(0.050),
  final ControlParam<double> inputGain = const .value(0.0),
  final double lookahead = 0.005,
}) extends AudioNode<LimiterProcessor> with TelemetryNode<LimiterReading> {
  /// Creates a mono [Limiter].
  factory mono(
    Outlet input, {
    ControlParam<double> ceiling = const .value(-0.3),
    ControlParam<double> release = const .value(0.050),
    ControlParam<double> inputGain = const .value(0.0),
    double lookahead = 0.005,
  }) => Limiter(
    channels: [input],
    ceiling: ceiling,
    release: release,
    inputGain: inputGain,
    lookahead: lookahead,
  );

  /// Creates a stereo-linked [Limiter].
  factory stereo(
    Outlet left,
    Outlet right, {
    ControlParam<double> ceiling = const .value(-0.3),
    ControlParam<double> release = const .value(0.050),
    ControlParam<double> inputGain = const .value(0.0),
    double lookahead = 0.005,
  }) => Limiter(
    channels: [left, right],
    ceiling: ceiling,
    release: release,
    inputGain: inputGain,
    lookahead: lookahead,
  );

  static const ceilingInlet = 0;
  static const releaseInlet = 1;
  static const inputGainInlet = 2;
  static const audioInletOffset = 3;

  /// Number of audio channels processed by this limiter.
  int get numChannels => channels.length;

  @override
  List<Inlet> get inlets => [
    Inlet(node: this, index: ceilingInlet, source: ceiling.outletOrNull),
    Inlet(node: this, index: releaseInlet, source: release.outletOrNull),
    Inlet(node: this, index: inputGainInlet, source: inputGain.outletOrNull),
    for (int i = 0; i < channels.length; i++)
      Inlet(node: this, index: audioInletOffset + i, source: channels[i]),
  ];

  @override
  List<Outlet> get outlets => [
    for (int i = 0; i < channels.length; i++) Outlet(node: this, index: i),
  ];

  /// Output outlet for mono usage.
  Outlet get outlet => outlets.first;

  /// Left output outlet for stereo usage.
  Outlet get left => outlets[0];

  /// Right output outlet for stereo usage.
  Outlet get right => outlets[1];

  @override
  List<AudioNodeError> get errors => [
    if (channels.isEmpty)
      const AudioNodeParamError(param: 'channels', error: 'must not be empty'),
    if (ceiling.valueOrNull != null && !ceiling.valueOrNull!.isFinite)
      const AudioNodeParamError(param: 'ceiling', error: 'must be finite'),
    if (release.valueOrNull != null && release.valueOrNull! < 0.0)
      const AudioNodeParamError(
        param: 'release',
        error: 'must be non-negative',
      ),
    if (inputGain.valueOrNull != null && !inputGain.valueOrNull!.isFinite)
      const AudioNodeParamError(param: 'inputGain', error: 'must be finite'),
    if (lookahead < 0.0 || !lookahead.isFinite)
      const AudioNodeParamError(
        param: 'lookahead',
        error: 'must be non-negative and finite',
      ),
  ];

  @override
  List<Object?> get fixedProps => [lookahead];

  @override
  List<Object?> get dynamicProps => [ceiling, release, inputGain];

  @override
  LimiterProcessor createProcessor() => LimiterProcessor(
    numChannels: numChannels,
    ceiling: ceiling.valueOrNull,
    release: release.valueOrNull,
    inputGain: inputGain.valueOrNull,
    lookahead: lookahead,
  );

  @override
  LimiterParams get params => (
    ceiling: ceiling.valueOrNull,
    release: release.valueOrNull,
    inputGain: inputGain.valueOrNull,
  );

  @override
  LimiterReading decodeTelemetry(Float32List data) =>
      LimiterReading(gainReductionDb: data[0], inputPeak: data[1]);
}

/// Runtime processor implementing linked multi-channel lookahead brickwall limiting.
class LimiterProcessor({
  required final int numChannels,
  var double? ceiling = -0.3,
  var double? release = 0.050,
  var double? inputGain = 0.0,
  final double lookahead = 0.005,
}) implements TelemetryProcessor {
  // Parameter caches to avoid redundant exp/pow calls when static or constant CV.
  int _sampleRate = 0;
  double _lastCeilingDb = double.nan;
  double _cachedCeilingLinear = 1.0;
  double _lastRelease = -1.0;
  double _cachedAlphaRel = 0.0;
  double _lastInputGainDb = double.nan;
  double _cachedInputGainLinear = 1.0;

  // Lookahead state, allocated lazily on first process() or sampleRate change.
  int _lookaheadSamples = 0;
  int _windowSize = 1;
  double _invWindowSize = 1.0;
  List<Float32List>? _delayLines;
  int _delayWriteIdx = 0;
  late final Float64List _delayedScratch = Float64List(numChannels);

  // Monotonic deque tracking sliding max peak over [_windowSize] samples.
  Int32List _dequeIndices = Int32List(0);
  Float64List _dequeValues = Float64List(0);
  int _dequeHead = 0;
  int _dequeTail = 0;
  int _dequeCount = 0;
  int _sampleIndex = 0;

  // Moving-average FIR buffer over [_windowSize] envelope samples.
  Float64List _avgBuffer = Float64List(0);
  double _avgSum = 1.0;
  int _avgIdx = 0;
  int _avgRefreshCounter = 0;

  double _envelopeGain = 1.0;
  double _lastAppliedGain = 1.0;

  // Telemetry accumulators reset on flush.
  double _telemetryMinGain = 1.0;
  double _telemetryMaxInputPeak = 0.0;
  int _telemetrySampleCount = 0;

  /// Lookahead latency in samples at the active sample rate (`0` before first
  /// [process] call or when `lookahead == 0.0`).
  int get lookaheadSamples => _lookaheadSamples;

  /// Current pre-averaged release envelope linear gain in `(0.0, 1.0]`.
  double get envelopeGain => _envelopeGain;

  /// Most recently applied output gain factor in `[0.0, 1.0]`.
  double get lastAppliedGain => _lastAppliedGain;

  /// Most recently applied gain reduction in decibels (`>= 0.0`).
  double get gainReductionDb =>
      _lastAppliedGain >= 1.0 ? 0.0 : -gainToDb(_lastAppliedGain);

  @override
  int get telemetryLength => 2;

  @override
  void update(Object params) {
    final p = params as LimiterParams;
    ceiling = p.ceiling;
    release = p.release;
    inputGain = p.inputGain;
  }

  @pragma('vm:prefer-inline')
  static double _calcAlpha(double timeSeconds, double sampleRate) {
    if (timeSeconds <= 0.0 || sampleRate <= 0.0) return 0.0;
    return math.exp(-1.0 / (sampleRate * timeSeconds));
  }

  void _ensureBuffers(int sampleRate) {
    if (_sampleRate == sampleRate) return;
    _sampleRate = sampleRate;

    // Force release coefficient recomputation at the new sample rate.
    _lastRelease = -1.0;

    final int laSamples = lookahead > 0.0 && lookahead.isFinite
        ? (lookahead * sampleRate).round()
        : 0;
    _lookaheadSamples = laSamples;
    _windowSize = laSamples + 1;
    _invWindowSize = 1.0 / _windowSize;

    _delayWriteIdx = 0;
    _dequeHead = 0;
    _dequeTail = 0;
    _dequeCount = 0;
    _sampleIndex = 0;
    _avgIdx = 0;
    _avgRefreshCounter = 0;
    _envelopeGain = 1.0;
    _lastAppliedGain = 1.0;

    if (laSamples > 0) {
      _delayLines = List.generate(numChannels, (_) => Float32List(laSamples));
      _dequeIndices = Int32List(_windowSize);
      _dequeValues = Float64List(_windowSize);
      _avgBuffer = Float64List(_windowSize)..fillRange(0, _windowSize, 1.0);
      _avgSum = _windowSize.toDouble();
    } else {
      _delayLines = null;
      _dequeIndices = Int32List(0);
      _dequeValues = Float64List(0);
      _avgBuffer = Float64List(0);
      _avgSum = 1.0;
    }
  }

  @pragma('vm:prefer-inline')
  double _pushWindowPeak(double peak) {
    final int windowSize = _windowSize;
    final indices = _dequeIndices;
    final values = _dequeValues;

    int sampleIdx = _sampleIndex;
    if (sampleIdx >= 0x3FFFFFFF) {
      final int shift = sampleIdx - windowSize;
      for (int k = 0; k < _dequeCount; k++) {
        final int pos = (_dequeHead + k) % windowSize;
        indices[pos] -= shift;
      }
      sampleIdx -= shift;
    }

    // Pop smaller or equal peaks from back so deque stays strictly decreasing.
    while (_dequeCount > 0) {
      final int back = (_dequeTail - 1 + windowSize) % windowSize;
      if (values[back] > peak) break;
      _dequeTail = back;
      _dequeCount--;
    }

    indices[_dequeTail] = sampleIdx;
    values[_dequeTail] = peak;
    _dequeTail = (_dequeTail + 1) % windowSize;
    _dequeCount++;

    // Evict expired front entries outside [sampleIdx - lookaheadSamples, sampleIdx].
    while (_dequeCount > 0 && sampleIdx - indices[_dequeHead] >= windowSize) {
      _dequeHead = (_dequeHead + 1) % windowSize;
      _dequeCount--;
    }

    _sampleIndex = sampleIdx + 1;
    return values[_dequeHead];
  }

  @pragma('vm:prefer-inline')
  double _advanceLookaheadAverage(double env) {
    final int windowSize = _windowSize;
    final avgBuf = _avgBuffer;

    final double old = avgBuf[_avgIdx];
    avgBuf[_avgIdx] = env;
    _avgSum += env - old;

    _avgIdx++;
    if (_avgIdx == windowSize) {
      _avgIdx = 0;
    }

    // Periodically recompute running sum to prevent floating-point drift.
    _avgRefreshCounter++;
    if (_avgRefreshCounter >= windowSize) {
      _avgRefreshCounter = 0;
      double exactSum = 0.0;
      for (int k = 0; k < windowSize; k++) {
        exactSum += avgBuf[k];
      }
      _avgSum = exactSum;
    }

    final double avg = _avgSum * _invWindowSize;
    if (avg >= 1.0) return 1.0;
    if (avg <= 0.0) return 0.0;
    return avg;
  }

  @pragma('vm:prefer-inline')
  double _ceilingLinearFor(double ceilingDb) {
    if (ceilingDb != _lastCeilingDb) {
      _lastCeilingDb = ceilingDb;
      _cachedCeilingLinear = ceilingDb.isFinite
          ? dbToGain(ceilingDb)
          : (ceilingDb < 0.0 ? 0.0 : 1.0);
    }
    return _cachedCeilingLinear;
  }

  @pragma('vm:prefer-inline')
  double _releaseAlphaFor(double releaseSec, double sampleRate) {
    if (releaseSec != _lastRelease) {
      _lastRelease = releaseSec;
      _cachedAlphaRel = _calcAlpha(releaseSec, sampleRate);
    }
    return _cachedAlphaRel;
  }

  @pragma('vm:prefer-inline')
  double _inputGainLinearFor(double gainDb) {
    if (gainDb != _lastInputGainDb) {
      _lastInputGainDb = gainDb;
      _cachedInputGainLinear = gainDb.isFinite ? dbToGain(gainDb) : 1.0;
    }
    return _cachedInputGainLinear;
  }

  @override
  void process(
    ProcessContext context,
    List<Float32List> inputs,
    List<Float32List> outputs,
  ) {
    _ensureBuffers(context.sampleRate);

    final int length = context.vectorSize;
    final double sampleRate = context.sampleRate.toDouble();

    final double? staticCeiling = ceiling;
    final double? staticRelease = release;
    final double? staticInputGain = inputGain;

    final Float32List? ceilBuf = staticCeiling == null
        ? inputs[Limiter.ceilingInlet]
        : null;
    final Float32List? relBuf = staticRelease == null
        ? inputs[Limiter.releaseInlet]
        : null;
    final Float32List? gainBuf = staticInputGain == null
        ? inputs[Limiter.inputGainInlet]
        : null;

    double ceilingLinear = staticCeiling != null
        ? _ceilingLinearFor(staticCeiling)
        : 1.0;
    double alphaRel = staticRelease != null
        ? _releaseAlphaFor(staticRelease, sampleRate)
        : 0.0;
    double driveLinear = staticInputGain != null
        ? _inputGainLinearFor(staticInputGain)
        : 1.0;

    final int laSamples = _lookaheadSamples;
    final bool hasLookahead = laSamples > 0;
    final List<Float32List>? delayLines = _delayLines;
    final Float64List delayedScratch = _delayedScratch;

    int delayWriteIdx = _delayWriteIdx;
    double envGain = _envelopeGain;
    double lastApplied = _lastAppliedGain;
    double minGain = _telemetryMinGain;
    double maxInPeak = _telemetryMaxInputPeak;

    for (int i = 0; i < length; i++) {
      if (ceilBuf != null) {
        ceilingLinear = _ceilingLinearFor(ceilBuf[i]);
      }
      if (relBuf != null) {
        alphaRel = _releaseAlphaFor(relBuf[i], sampleRate);
      }
      if (gainBuf != null) {
        driveLinear = _inputGainLinearFor(gainBuf[i]);
      }

      double inPeak = 0.0;
      double delayedPeak = 0.0;

      if (hasLookahead) {
        for (int c = 0; c < numChannels; c++) {
          final double raw = inputs[Limiter.audioInletOffset + c][i];
          final double x = raw.isFinite ? raw * driveLinear : 0.0;
          final double absX = x < 0.0 ? -x : x;
          if (absX > inPeak) inPeak = absX;

          final delayBuf = delayLines![c];
          final double delayed = delayBuf[delayWriteIdx];
          delayBuf[delayWriteIdx] = x;
          delayedScratch[c] = delayed;

          final double absD = delayed < 0.0 ? -delayed : delayed;
          if (absD > delayedPeak) delayedPeak = absD;
        }
        delayWriteIdx++;
        if (delayWriteIdx == laSamples) {
          delayWriteIdx = 0;
        }
      } else {
        for (int c = 0; c < numChannels; c++) {
          final double raw = inputs[Limiter.audioInletOffset + c][i];
          final double x = raw.isFinite ? raw * driveLinear : 0.0;
          delayedScratch[c] = x;
          final double absX = x < 0.0 ? -x : x;
          if (absX > inPeak) inPeak = absX;
        }
        delayedPeak = inPeak;
      }

      if (inPeak > maxInPeak) maxInPeak = inPeak;

      final double windowPeak = hasLookahead ? _pushWindowPeak(inPeak) : inPeak;
      final double targetGain = ceilingLinear <= 0.0
          ? 0.0
          : (windowPeak > ceilingLinear ? ceilingLinear / windowPeak : 1.0);

      if (targetGain <= envGain) {
        envGain = targetGain;
      } else {
        envGain = alphaRel * envGain + (1.0 - alphaRel) * targetGain;
        if (targetGain == 1.0 && 1.0 - envGain < 1e-5) {
          envGain = 1.0;
        }
      }

      double gain = hasLookahead ? _advanceLookaheadAverage(envGain) : envGain;

      // Guard against dynamic ceiling reductions mid-lookahead or float drift.
      if (ceilingLinear <= 0.0) {
        gain = 0.0;
      } else if (delayedPeak * gain > ceilingLinear) {
        gain = ceilingLinear / delayedPeak;
      }
      if (gain > 1.0) gain = 1.0;
      if (gain < 0.0) gain = 0.0;

      lastApplied = gain;
      if (gain < minGain) minGain = gain;

      for (int c = 0; c < numChannels; c++) {
        outputs[c][i] = delayedScratch[c] * gain;
      }
    }

    _delayWriteIdx = delayWriteIdx;
    _envelopeGain = envGain;
    _lastAppliedGain = lastApplied;
    _telemetryMinGain = minGain;
    _telemetryMaxInputPeak = maxInPeak;
    _telemetrySampleCount += length;
  }

  @override
  bool writeTelemetry(Float32List out, int offset) {
    if (_telemetrySampleCount == 0) return false;

    final double minGain = _telemetryMinGain;
    out[offset] = minGain >= 1.0 ? 0.0 : -gainToDb(minGain);
    out[offset + 1] = _telemetryMaxInputPeak;

    _telemetryMinGain = 1.0;
    _telemetryMaxInputPeak = 0.0;
    _telemetrySampleCount = 0;
    return true;
  }
}

/// Convenience extension for inserting a mono lookahead [Limiter] on an [Outlet].
extension OutletLimiterExtension on Outlet {
  /// Applies lookahead brickwall limiting to this outlet.
  Limiter limiter({
    ControlParam<double> ceiling = const .value(-0.3),
    ControlParam<double> release = const .value(0.050),
    ControlParam<double> inputGain = const .value(0.0),
    double lookahead = 0.005,
  }) => .mono(
    this,
    ceiling: ceiling,
    release: release,
    inputGain: inputGain,
    lookahead: lookahead,
  );
}
