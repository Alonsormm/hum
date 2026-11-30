import 'dart:math' as math;
import 'dart:typed_data';

import 'package:hum/hum.dart';

typedef PhaserParams = ({
  double? rate,
  double? depth,
  double? minFreq,
  double? maxFreq,
  double? feedback,
  double? mix,
  double stereoPhase,
  int stages,
  double interpTime,
});

/// Multi-stage allpass phaser modulation effect.
///
/// Routes audio through a cascade of 1st-order allpass filters whose break
/// frequencies are swept logarithmically by an internal LFO (or an optional
/// external CV [modulation] signal). Summing the phase-shifted wet signal with
/// the dry input creates sweeping spectral notches (`stages ~/ 2` notches for
/// even stage counts).
///
/// - **`stages`**: Number of cascaded 1st-order allpass stages (classic values:
///   4, 6, 8, or 12). Defaults to `4` (2 notches).
/// - **`rate`**: Internal LFO frequency in Hz (typically 0.1 to 5.0 Hz). Ignored
///   when [modulation] is connected.
/// - **`depth`**: Sweep depth in `[0.0, 1.0]`, centered geometrically between
///   [minFreq] and [maxFreq]. `0.0` parks the notches at the geometric center;
///   `1.0` sweeps the full `[minFreq, maxFreq]` range.
/// - **`minFreq`** / **`maxFreq`**: Lower and upper sweep bounds in Hz.
/// - **`feedback`**: Amount of wet cascade output fed back to the first stage
///   in `[-0.95, 0.95]`. Positive values accentuate resonant peaks between
///   notches; negative values invert feedback phase for a hollower sweep.
/// - **`mix`**: Linear dry/wet blend in `[0.0, 1.0]`. `0.5` produces maximum
///   notch cancellation with unity passband gain; `1.0` outputs pure phase
///   dispersion.
/// - **`modulation`**: Optional external bipolar CV (`[-1.0, 1.0]`) replacing
///   the internal LFO to drive notch center frequencies.
/// - **`stereoPhase`**: LFO phase offset between channels in radians. Defaults
///   to `pi / 2` (90 degrees) for quadrature stereo movement.
/// - **`interpTime`**: Smoothing time in seconds for clickless parameter
///   updates via [SmoothedValue].
class Phaser({
  required final List<Outlet> channels,
  final int? outputsCount,
  final int stages = 4,
  final ControlParam<double> rate = const .value(0.5),
  final ControlParam<double> depth = const .value(1.0),
  final ControlParam<double> minFreq = const .value(200.0),
  final ControlParam<double> maxFreq = const .value(3000.0),
  final ControlParam<double> feedback = const .value(0.5),
  final ControlParam<double> mix = const .value(0.5),
  final Outlet? modulation,
  final double stereoPhase = math.pi * 0.5,
  final double interpTime = 0.02,
}) extends AudioNode<PhaserProcessor> {
  int get numChannels => channels.length;
  int get numOutputs => outputsCount ?? channels.length;

  /// Creates a mono [Phaser] effect.
  factory mono({
    required Outlet input,
    int stages = 4,
    ControlParam<double> rate = const .value(0.5),
    ControlParam<double> depth = const .value(1.0),
    ControlParam<double> minFreq = const .value(200.0),
    ControlParam<double> maxFreq = const .value(3000.0),
    ControlParam<double> feedback = const .value(0.5),
    ControlParam<double> mix = const .value(0.5),
    Outlet? modulation,
    double interpTime = 0.02,
  }) => Phaser(
    channels: [input],
    outputsCount: 1,
    stages: stages,
    rate: rate,
    depth: depth,
    minFreq: minFreq,
    maxFreq: maxFreq,
    feedback: feedback,
    mix: mix,
    modulation: modulation,
    interpTime: interpTime,
  );

  /// Creates a stereo [Phaser] effect with phase-offset LFO modulation between
  /// the left and right channels.
  factory stereo({
    required Outlet leftInput,
    required Outlet rightInput,
    int stages = 4,
    ControlParam<double> rate = const .value(0.5),
    ControlParam<double> depth = const .value(1.0),
    ControlParam<double> minFreq = const .value(200.0),
    ControlParam<double> maxFreq = const .value(3000.0),
    ControlParam<double> feedback = const .value(0.5),
    ControlParam<double> mix = const .value(0.5),
    Outlet? modulation,
    double stereoPhase = math.pi * 0.5,
    double interpTime = 0.02,
  }) => Phaser(
    channels: [leftInput, rightInput],
    outputsCount: 2,
    stages: stages,
    rate: rate,
    depth: depth,
    minFreq: minFreq,
    maxFreq: maxFreq,
    feedback: feedback,
    mix: mix,
    modulation: modulation,
    stereoPhase: stereoPhase,
    interpTime: interpTime,
  );

  /// Spreads a single mono [input] across two stereo outputs with quadrature
  /// LFO phase offset.
  factory toStereo({
    required Outlet input,
    int stages = 4,
    ControlParam<double> rate = const .value(0.5),
    ControlParam<double> depth = const .value(1.0),
    ControlParam<double> minFreq = const .value(200.0),
    ControlParam<double> maxFreq = const .value(3000.0),
    ControlParam<double> feedback = const .value(0.5),
    ControlParam<double> mix = const .value(0.5),
    Outlet? modulation,
    double stereoPhase = math.pi * 0.5,
    double interpTime = 0.02,
  }) => Phaser(
    channels: [input],
    outputsCount: 2,
    stages: stages,
    rate: rate,
    depth: depth,
    minFreq: minFreq,
    maxFreq: maxFreq,
    feedback: feedback,
    mix: mix,
    modulation: modulation,
    stereoPhase: stereoPhase,
    interpTime: interpTime,
  );

  static const rateInlet = 0;
  static const depthInlet = 1;
  static const minFreqInlet = 2;
  static const maxFreqInlet = 3;
  static const feedbackInlet = 4;
  static const mixInlet = 5;
  static const modulationInlet = 6;
  static const audioInletOffset = 7;

  @override
  List<Inlet> get inlets => [
    Inlet(node: this, index: rateInlet, source: rate.outletOrNull),
    Inlet(node: this, index: depthInlet, source: depth.outletOrNull),
    Inlet(node: this, index: minFreqInlet, source: minFreq.outletOrNull),
    Inlet(node: this, index: maxFreqInlet, source: maxFreq.outletOrNull),
    Inlet(node: this, index: feedbackInlet, source: feedback.outletOrNull),
    Inlet(node: this, index: mixInlet, source: mix.outletOrNull),
    Inlet(node: this, index: modulationInlet, source: modulation),
    for (int i = 0; i < channels.length; i++)
      Inlet(node: this, index: audioInletOffset + i, source: channels[i]),
  ];

  @override
  List<Outlet> get outlets =>
      List.generate(numOutputs, (i) => Outlet(node: this, index: i));

  Outlet get outlet => outlets.first;
  Outlet get left => outlets[0];
  Outlet get right => outlets[1];

  @override
  PhaserProcessor createProcessor() => PhaserProcessor(
    numInputs: channels.length,
    numOutputs: numOutputs,
    stages: stages,
    rate: rate.valueOrNull,
    depth: depth.valueOrNull,
    minFreq: minFreq.valueOrNull,
    maxFreq: maxFreq.valueOrNull,
    feedback: feedback.valueOrNull,
    mix: mix.valueOrNull,
    hasModulation: modulation != null,
    stereoPhase: stereoPhase,
    interpTime: interpTime,
  );

  @override
  PhaserParams get params => (
    rate: rate.valueOrNull,
    depth: depth.valueOrNull,
    minFreq: minFreq.valueOrNull,
    maxFreq: maxFreq.valueOrNull,
    feedback: feedback.valueOrNull,
    mix: mix.valueOrNull,
    stereoPhase: stereoPhase,
    stages: stages,
    interpTime: interpTime,
  );

  @override
  List<AudioNodeError> get errors => [
    if (channels.isEmpty)
      const AudioNodeParamError(
        param: 'channels',
        error: 'must have at least 1 channel',
      ),
    if (outputsCount != null && outputsCount! < 1)
      const AudioNodeParamError(
        param: 'outputsCount',
        error: 'must be at least 1',
      ),
    if (stages < 1)
      const AudioNodeParamError(param: 'stages', error: 'must be at least 1'),
    if (minFreq.valueOrNull != null && minFreq.valueOrNull! <= 0.0)
      const AudioNodeParamError(param: 'minFreq', error: 'must be positive'),
    if (maxFreq.valueOrNull != null && maxFreq.valueOrNull! <= 0.0)
      const AudioNodeParamError(param: 'maxFreq', error: 'must be positive'),
    if (minFreq.valueOrNull != null &&
        maxFreq.valueOrNull != null &&
        minFreq.valueOrNull! > maxFreq.valueOrNull!)
      const AudioNodeParamError(param: 'minFreq', error: 'must be <= maxFreq'),
    if (interpTime < 0.0)
      const AudioNodeParamError(
        param: 'interpTime',
        error: 'must be non-negative',
      ),
  ];

  @override
  List<Object?> get fixedProps => [stages, modulation != null];

  @override
  List<Object?> get dynamicProps => [
    rate,
    depth,
    minFreq,
    maxFreq,
    feedback,
    mix,
    stereoPhase,
    interpTime,
  ];
}

/// Real-time audio processor for [Phaser].
///
/// Implements a per-channel cascade of 1st-order allpass filters in Direct Form
/// II Transposed with double-precision filter states, feedback, linear dry/wet
/// mixing, and [SmoothedValue] parameter interpolation.
class PhaserProcessor({
  required final int numInputs,
  required final int numOutputs,
  final int stages = 4,
  var double? rate = 0.5,
  var double? depth = 1.0,
  var double? minFreq = 200.0,
  var double? maxFreq = 3000.0,
  var double? feedback = 0.5,
  var double? mix = 0.5,
  final bool hasModulation = false,
  var double stereoPhase = math.pi * 0.5,
  var double interpTime = 0.02,
}) implements AudioProcessor {
  static const double _twoPi = 2.0 * math.pi;

  late final List<Float64List> _states = List.generate(
    numOutputs,
    (_) => Float64List(stages),
  );
  late final Float64List _lastWet = Float64List(numOutputs);
  double _lfoPhase = 0.0;

  late final SmoothedValue _rateSmoother = SmoothedValue(rate ?? 0.5);
  late final SmoothedValue _depthSmoother = SmoothedValue(depth ?? 1.0);
  late final SmoothedValue _minFreqSmoother = SmoothedValue(minFreq ?? 200.0);
  late final SmoothedValue _maxFreqSmoother = SmoothedValue(maxFreq ?? 3000.0);
  late final SmoothedValue _feedbackSmoother = SmoothedValue(feedback ?? 0.5);
  late final SmoothedValue _mixSmoother = SmoothedValue(mix ?? 0.5);

  @override
  void update(Object params) {
    final p = params as PhaserParams;
    final oldRate = rate;
    final oldDepth = depth;
    final oldMinFreq = minFreq;
    final oldMaxFreq = maxFreq;
    final oldFeedback = feedback;
    final oldMix = mix;

    rate = p.rate;
    depth = p.depth;
    minFreq = p.minFreq;
    maxFreq = p.maxFreq;
    feedback = p.feedback;
    mix = p.mix;
    stereoPhase = p.stereoPhase;
    interpTime = p.interpTime;

    _updateSmoother(_rateSmoother, oldRate, p.rate);
    _updateSmoother(_depthSmoother, oldDepth, p.depth);
    _updateSmoother(_minFreqSmoother, oldMinFreq, p.minFreq);
    _updateSmoother(_maxFreqSmoother, oldMaxFreq, p.maxFreq);
    _updateSmoother(_feedbackSmoother, oldFeedback, p.feedback);
    _updateSmoother(_mixSmoother, oldMix, p.mix);
  }

  void _updateSmoother(
    SmoothedValue smoother,
    double? oldValue,
    double? newValue,
  ) {
    if (newValue == null) return;
    if (oldValue == null || interpTime <= 0.0) {
      smoother.snapTo(newValue);
    } else {
      smoother.setTarget(newValue);
    }
  }

  @pragma('vm:prefer-inline')
  static double _allpassCoeff(double freq, double piOverSr) {
    final t = math.tan(piOverSr * freq);
    return (t - 1.0) / (t + 1.0);
  }

  @override
  void process(
    ProcessContext context,
    List<Float32List> inputs,
    List<Float32List> outputs,
  ) {
    final length = context.vectorSize;
    final sampleRate = context.sampleRate.toDouble();
    final invSampleRate = 1.0 / sampleRate;
    final piOverSr = math.pi * invSampleRate;
    final maxAllowedFreq = sampleRate * 0.45;

    _rateSmoother.configure(sampleRate: sampleRate, rampTime: interpTime);
    _depthSmoother.configure(sampleRate: sampleRate, rampTime: interpTime);
    _minFreqSmoother.configure(sampleRate: sampleRate, rampTime: interpTime);
    _maxFreqSmoother.configure(sampleRate: sampleRate, rampTime: interpTime);
    _feedbackSmoother.configure(sampleRate: sampleRate, rampTime: interpTime);
    _mixSmoother.configure(sampleRate: sampleRate, rampTime: interpTime);

    final int audioOffset = inputs.length > Phaser.audioInletOffset
        ? Phaser.audioInletOffset
        : 0;

    final Float32List? rateBuf =
        rate == null && inputs.length > Phaser.rateInlet
        ? inputs[Phaser.rateInlet]
        : null;
    final Float32List? depthBuf =
        depth == null && inputs.length > Phaser.depthInlet
        ? inputs[Phaser.depthInlet]
        : null;
    final Float32List? minFreqBuf =
        minFreq == null && inputs.length > Phaser.minFreqInlet
        ? inputs[Phaser.minFreqInlet]
        : null;
    final Float32List? maxFreqBuf =
        maxFreq == null && inputs.length > Phaser.maxFreqInlet
        ? inputs[Phaser.maxFreqInlet]
        : null;
    final Float32List? fbBuf =
        feedback == null && inputs.length > Phaser.feedbackInlet
        ? inputs[Phaser.feedbackInlet]
        : null;
    final Float32List? mixBuf = mix == null && inputs.length > Phaser.mixInlet
        ? inputs[Phaser.mixInlet]
        : null;
    final Float32List? modBuf =
        hasModulation && inputs.length > Phaser.modulationInlet
        ? inputs[Phaser.modulationInlet]
        : null;

    final bool rateSettled = rateBuf == null && _rateSmoother.isSettled;
    final bool depthSettled = depthBuf == null && _depthSmoother.isSettled;
    final bool minFreqSettled =
        minFreqBuf == null && _minFreqSmoother.isSettled;
    final bool maxFreqSettled =
        maxFreqBuf == null && _maxFreqSmoother.isSettled;
    final bool fbSettled = fbBuf == null && _feedbackSmoother.isSettled;
    final bool mixSettled = mixBuf == null && _mixSmoother.isSettled;

    final double constRate = _rateSmoother.current.fastClamp(0.0, 20.0);
    final double constDepth = _depthSmoother.current.fastClamp(0.0, 1.0);
    final double constLo = _minFreqSmoother.current.fastClamp(
      20.0,
      maxAllowedFreq,
    );
    final double constHi = _maxFreqSmoother.current.fastClamp(
      constLo,
      maxAllowedFreq,
    );
    final bool freqBoundsConstant = minFreqSettled && maxFreqSettled;
    final double constLogRatio = freqBoundsConstant && constHi > constLo
        ? math.log(constHi / constLo)
        : 0.0;
    final double constFb = _feedbackSmoother.current.fastClamp(-0.95, 0.95);
    final double constMix = _mixSmoother.current.fastClamp(0.0, 1.0);
    final double constDry = 1.0 - constMix;
    final double constWet = constMix;

    final double phaseOffsetPerChannel = stereoPhase / _twoPi;
    final bool sharedCoeff =
        modBuf != null || numOutputs == 1 || stereoPhase == 0.0;
    double lfoPhase = _lfoPhase;

    for (int i = 0; i < length; i++) {
      final double curRate = rateBuf != null
          ? rateBuf[i].fastClamp(0.0, 20.0)
          : (rateSettled
                ? constRate
                : _rateSmoother.next().fastClamp(0.0, 20.0));
      final double curDepth = depthBuf != null
          ? depthBuf[i].fastClamp(0.0, 1.0)
          : (depthSettled
                ? constDepth
                : _depthSmoother.next().fastClamp(0.0, 1.0));

      final double lo;
      final double logRatio;
      if (freqBoundsConstant) {
        lo = constLo;
        logRatio = constLogRatio;
      } else {
        lo =
            (minFreqBuf != null
                    ? minFreqBuf[i]
                    : (minFreqSettled
                          ? _minFreqSmoother.current
                          : _minFreqSmoother.next()))
                .fastClamp(20.0, maxAllowedFreq);
        final hi =
            (maxFreqBuf != null
                    ? maxFreqBuf[i]
                    : (maxFreqSettled
                          ? _maxFreqSmoother.current
                          : _maxFreqSmoother.next()))
                .fastClamp(lo, maxAllowedFreq);
        logRatio = hi > lo ? math.log(hi / lo) : 0.0;
      }

      final double fb = fbBuf != null
          ? fbBuf[i].fastClamp(-0.95, 0.95)
          : (fbSettled
                ? constFb
                : _feedbackSmoother.next().fastClamp(-0.95, 0.95));

      final double dryGain;
      final double wetGain;
      if (mixSettled) {
        dryGain = constDry;
        wetGain = constWet;
      } else {
        final m = (mixBuf != null ? mixBuf[i] : _mixSmoother.next()).fastClamp(
          0.0,
          1.0,
        );
        dryGain = 1.0 - m;
        wetGain = m;
      }

      // Actual DSP code starts here
      if (sharedCoeff) {
        final double modVal = modBuf != null
            ? modBuf[i].fastClamp(-1.0, 1.0)
            : math.sin(lfoPhase * _twoPi);
        final double norm = 0.5 + 0.5 * curDepth * modVal;
        final double freq = logRatio > 0.0
            ? lo * math.exp(logRatio * norm)
            : lo;
        final double a = _allpassCoeff(freq, piOverSr);

        for (int c = 0; c < numOutputs; c++) {
          final int inChannelIndex = audioOffset + (c < numInputs ? c : 0);
          final double inSample = inputs[inChannelIndex][i];
          final chStates = _states[c];

          double sample = inSample + _lastWet[c] * fb;
          for (int s = 0; s < stages; s++) {
            final state = chStates[s];
            final y = a * sample + state;
            chStates[s] = sample - a * y;
            sample = y;
          }
          _lastWet[c] = sample;

          outputs[c][i] = inSample * dryGain + sample * wetGain;
        }
      } else {
        for (int c = 0; c < numOutputs; c++) {
          final int inChannelIndex = audioOffset + (c < numInputs ? c : 0);
          final double inSample = inputs[inChannelIndex][i];

          final double chPhase = (lfoPhase + c * phaseOffsetPerChannel) % 1.0;
          final double modVal = math.sin(chPhase * _twoPi);
          final double norm = 0.5 + 0.5 * curDepth * modVal;
          final double freq = logRatio > 0.0
              ? lo * math.exp(logRatio * norm)
              : lo;
          final double a = _allpassCoeff(freq, piOverSr);

          final chStates = _states[c];
          double sample = inSample + _lastWet[c] * fb;
          for (int s = 0; s < stages; s++) {
            final state = chStates[s];
            final y = a * sample + state;
            chStates[s] = sample - a * y;
            sample = y;
          }
          _lastWet[c] = sample;

          outputs[c][i] = inSample * dryGain + sample * wetGain;
        }
      }

      if (modBuf == null) {
        lfoPhase = (lfoPhase + curRate * invSampleRate) % 1.0;
      }
    }

    _lfoPhase = lfoPhase;
  }
}

extension PhaserOutletExtension on Outlet {
  /// Routes this outlet through a [Phaser] effect.
  Phaser phaser({
    int stages = 4,
    ControlParam<double> rate = const .value(0.5),
    ControlParam<double> depth = const .value(1.0),
    ControlParam<double> minFreq = const .value(200.0),
    ControlParam<double> maxFreq = const .value(3000.0),
    ControlParam<double> feedback = const .value(0.5),
    ControlParam<double> mix = const .value(0.5),
    Outlet? modulation,
    double stereoPhase = math.pi * 0.5,
    double interpTime = 0.02,
    bool toStereo = false,
  }) => toStereo
      ? .toStereo(
          input: this,
          stages: stages,
          rate: rate,
          depth: depth,
          minFreq: minFreq,
          maxFreq: maxFreq,
          feedback: feedback,
          mix: mix,
          modulation: modulation,
          stereoPhase: stereoPhase,
          interpTime: interpTime,
        )
      : .mono(
          input: this,
          stages: stages,
          rate: rate,
          depth: depth,
          minFreq: minFreq,
          maxFreq: maxFreq,
          feedback: feedback,
          mix: mix,
          modulation: modulation,
          interpTime: interpTime,
        );
}
