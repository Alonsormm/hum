import 'dart:math' as math;
import 'dart:typed_data';

import 'package:hum/hum.dart';

/// Level detection strategy used by [EnvelopeFollower].
enum EnvelopeDetectionMode {
  /// Tracks instantaneous absolute peak amplitude across channels (`max |x|`).
  ///
  /// Fast transient response; ideal for percussive triggers and snappy
  /// auto-wah / envelope filters.
  peak,

  /// Tracks root-mean-square energy (`sqrt(smooth(mean(x^2)))`).
  ///
  /// Smoother loudness tracking; ideal for vocals, bass, and sidechain ducking.
  rms,
}

/// Parameter bag for updating an [EnvelopeFollowerProcessor] in-place.
typedef EnvelopeFollowerParams = ({
  double? attack,
  double? release,
  EnvelopeDetectionMode mode,
});

/// Extracts a smooth, unipolar (`>= 0.0`) amplitude control signal (CV) from
/// one or more audio [channels].
///
/// Useful for auto-wah / envelope-modulated filters, dynamic FX sends, and
/// sidechain ducking:
///
/// 1. **Rectification / Energy Detection**: Computes linked peak (`max |x|`) or
///    mean-square energy (`mean(x^2)`) across [channels] (sanitizing any
///    non-finite samples to `0.0`).
/// 2. **Asymmetric 1-Pole Ballistics**: Smooths rising levels with [attack] and
///    falling levels with [release] (`alpha = exp(-1 / (sampleRate * time))`).
/// 3. **Unipolar CV Output**: Emits the resulting linear envelope on [outlet]
///    (and throttled snapshots via [TelemetryNode]).
class EnvelopeFollower({
  required final List<Outlet> channels,
  final ControlParam<double> attack = const .value(0.005),
  final ControlParam<double> release = const .value(0.100),
  final EnvelopeDetectionMode mode = .peak,
}) extends AudioNode<EnvelopeFollowerProcessor> with TelemetryNode<double> {
  /// Creates a mono [EnvelopeFollower] tracking [input].
  factory mono(
    Outlet input, {
    ControlParam<double> attack = const .value(0.005),
    ControlParam<double> release = const .value(0.100),
    EnvelopeDetectionMode mode = .peak,
  }) => EnvelopeFollower(
    channels: [input],
    attack: attack,
    release: release,
    mode: mode,
  );

  /// Creates a stereo-linked [EnvelopeFollower] outputting a single combined
  /// CV [outlet] from [left] and [right].
  factory stereo(
    Outlet left,
    Outlet right, {
    ControlParam<double> attack = const .value(0.005),
    ControlParam<double> release = const .value(0.100),
    EnvelopeDetectionMode mode = .peak,
  }) => EnvelopeFollower(
    channels: [left, right],
    attack: attack,
    release: release,
    mode: mode,
  );

  static const attackInlet = 0;
  static const releaseInlet = 1;
  static const audioInletOffset = 2;

  /// Number of input channels tracked by this envelope follower.
  int get numChannels => channels.length;

  @override
  List<Inlet> get inlets => [
    Inlet(node: this, index: attackInlet, source: attack.outletOrNull),
    Inlet(node: this, index: releaseInlet, source: release.outletOrNull),
    for (int i = 0; i < channels.length; i++)
      Inlet(node: this, index: audioInletOffset + i, source: channels[i]),
  ];

  @override
  List<Outlet> get outlets => [Outlet(node: this, index: 0)];

  /// Unipolar (`>= 0.0`) amplitude CV outlet.
  Outlet get outlet => outlets.first;

  @override
  List<AudioNodeError> get errors => [
    if (channels.isEmpty)
      const AudioNodeParamError(param: 'channels', error: 'must not be empty'),
    if (attack.valueOrNull != null && attack.valueOrNull! < 0.0)
      const AudioNodeParamError(
        param: 'attack',
        error: 'must be non-negative',
      ),
    if (release.valueOrNull != null && release.valueOrNull! < 0.0)
      const AudioNodeParamError(
        param: 'release',
        error: 'must be non-negative',
      ),
  ];

  @override
  List<Object?> get fixedProps => const [];

  @override
  List<Object?> get dynamicProps => [attack, release, mode];

  @override
  EnvelopeFollowerProcessor createProcessor() => EnvelopeFollowerProcessor(
    numChannels: numChannels,
    attack: attack.valueOrNull,
    release: release.valueOrNull,
    mode: mode,
  );

  @override
  EnvelopeFollowerParams get params => (
    attack: attack.valueOrNull,
    release: release.valueOrNull,
    mode: mode,
  );

  @override
  double decodeTelemetry(Float32List data) => data[0];
}

/// Runtime processor for [EnvelopeFollower].
class EnvelopeFollowerProcessor({
  required final int numChannels,
  var double? attack = 0.005,
  var double? release = 0.100,
  var EnvelopeDetectionMode mode = .peak,
}) implements TelemetryProcessor {
  // Stored as linear amplitude in peak mode, or mean-squared power in rms mode.
  double _state = 0.0;
  double _currentLevel = 0.0;

  double _lastSampleRate = 0.0;
  double _lastAttack = -1.0;
  double _lastRelease = -1.0;
  double _cachedAlphaAttack = 0.0;
  double _cachedAlphaRelease = 0.0;

  double _telemetryPeak = 0.0;
  double _lastFlushedPeak = 0.0;
  int _telemetrySampleCount = 0;

  /// Most recently computed unipolar envelope amplitude (`>= 0.0`).
  double get currentLevel => _currentLevel;

  @override
  int get telemetryLength => 1;

  @override
  void update(Object params) {
    final p = params as EnvelopeFollowerParams;
    final oldMode = mode;
    attack = p.attack;
    release = p.release;
    mode = p.mode;

    if (oldMode != p.mode) {
      if (p.mode == .rms) {
        _state = _state * _state;
      } else {
        _state = _state > 0.0 ? math.sqrt(_state) : 0.0;
      }
    }
  }

  @pragma('vm:prefer-inline')
  static double _calcAlpha(double timeSeconds, double sampleRate) {
    if (timeSeconds <= 0.0 || sampleRate <= 0.0) return 0.0;
    return math.exp(-1.0 / (sampleRate * timeSeconds));
  }

  @pragma('vm:prefer-inline')
  double _attackAlphaFor(double attSec, double sampleRate) {
    if (sampleRate != _lastSampleRate || attSec != _lastAttack) {
      if (sampleRate != _lastSampleRate) {
        _lastSampleRate = sampleRate;
        _lastRelease = -1.0;
      }
      _lastAttack = attSec;
      _cachedAlphaAttack = _calcAlpha(attSec, sampleRate);
    }
    return _cachedAlphaAttack;
  }

  @pragma('vm:prefer-inline')
  double _releaseAlphaFor(double relSec, double sampleRate) {
    if (sampleRate != _lastSampleRate || relSec != _lastRelease) {
      if (sampleRate != _lastSampleRate) {
        _lastSampleRate = sampleRate;
        _lastAttack = -1.0;
      }
      _lastRelease = relSec;
      _cachedAlphaRelease = _calcAlpha(relSec, sampleRate);
    }
    return _cachedAlphaRelease;
  }

  @override
  void process(
    ProcessContext context,
    List<Float32List> inputs,
    List<Float32List> outputs,
  ) {
    final int length = context.vectorSize;
    final double sampleRate = context.sampleRate.toDouble();
    final Float32List out = outputs[0];

    final double? staticAttack = attack;
    final double? staticRelease = release;
    final Float32List? attBuf = staticAttack == null
        ? inputs[EnvelopeFollower.attackInlet]
        : null;
    final Float32List? relBuf = staticRelease == null
        ? inputs[EnvelopeFollower.releaseInlet]
        : null;

    double alphaAtt = staticAttack != null
        ? _attackAlphaFor(staticAttack, sampleRate)
        : 0.0;
    double alphaRel = staticRelease != null
        ? _releaseAlphaFor(staticRelease, sampleRate)
        : 0.0;

    final bool isRms = mode == .rms;
    final double invChannels = 1.0 / numChannels;

    double state = _state;
    double level = _currentLevel;
    double maxTelemetry = _telemetryPeak;

    for (int i = 0; i < length; i++) {
      if (attBuf != null) {
        alphaAtt = _attackAlphaFor(attBuf[i], sampleRate);
      }
      if (relBuf != null) {
        alphaRel = _releaseAlphaFor(relBuf[i], sampleRate);
      }

      if (isRms) {
        double sumSq = 0.0;
        for (int c = 0; c < numChannels; c++) {
          final double raw = inputs[EnvelopeFollower.audioInletOffset + c][i];
          if (raw.isFinite) {
            sumSq += raw * raw;
          }
        }
        final double meanSq = sumSq * invChannels;
        if (meanSq > state) {
          state = alphaAtt * state + (1.0 - alphaAtt) * meanSq;
        } else {
          state = alphaRel * state + (1.0 - alphaRel) * meanSq;
        }
        if (state < 1e-14) state = 0.0;
        level = state > 0.0 ? math.sqrt(state) : 0.0;
      } else {
        double peak = 0.0;
        for (int c = 0; c < numChannels; c++) {
          final double raw = inputs[EnvelopeFollower.audioInletOffset + c][i];
          if (raw.isFinite) {
            final double absVal = raw < 0.0 ? -raw : raw;
            if (absVal > peak) peak = absVal;
          }
        }
        if (peak > state) {
          state = alphaAtt * state + (1.0 - alphaAtt) * peak;
        } else {
          state = alphaRel * state + (1.0 - alphaRel) * peak;
        }
        if (state < 1e-7) state = 0.0;
        level = state;
      }

      if (level > maxTelemetry) maxTelemetry = level;
      out[i] = level;
    }

    _state = state;
    _currentLevel = level;
    _telemetryPeak = maxTelemetry;
    _telemetrySampleCount += length;
  }

  @override
  bool writeTelemetry(Float32List out, int offset) {
    if (_telemetrySampleCount == 0) return false;

    final double peak = _telemetryPeak;
    _telemetrySampleCount = 0;
    _telemetryPeak = 0.0;

    if (peak == 0.0 && _lastFlushedPeak == 0.0) {
      return false;
    }

    _lastFlushedPeak = peak;
    out[offset] = peak;
    return true;
  }
}

/// Convenience extension for extracting a mono [EnvelopeFollower] from an
/// [Outlet].
extension OutletEnvelopeFollowerExtension on Outlet {
  /// Extracts a smooth unipolar amplitude CV from this outlet.
  EnvelopeFollower envelopeFollower({
    ControlParam<double> attack = const .value(0.005),
    ControlParam<double> release = const .value(0.100),
    EnvelopeDetectionMode mode = .peak,
  }) => .mono(
    this,
    attack: attack,
    release: release,
    mode: mode,
  );
}

/// Convenience extension on [EnvelopeFollower] to remap its unipolar `[0, 1]`
/// output CV to `[outLow, outHigh]`.
extension EnvelopeFollowerMapRange on EnvelopeFollower {
  /// Linearly remaps this follower's unipolar envelope `[inLow, inHigh]`
  /// (default `[0.0, 1.0]`) to `[outLow, outHigh]`.
  MapRange mapRange(
    double outLow,
    double outHigh, {
    double inLow = 0.0,
    double inHigh = 1.0,
  }) => MapRange(
    input: outlet,
    inLow: .value(inLow),
    inHigh: .value(inHigh),
    outLow: .value(outLow),
    outHigh: .value(outHigh),
  );
}
