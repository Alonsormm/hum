import 'dart:math' as math;
import 'dart:typed_data';

import 'package:hum/hum.dart';

// TODO: consider oversampling, I think technically this node produces aliasing rn

/// Available non-linear transfer curves for [Saturator].
enum SaturationMode {
  /// Hyperbolic tangent saturation.
  ///
  /// Classic analog model representing magnetic tape and transistor saturation.
  /// Smoothly limits peaks towards +/-1.0 while introducing musical odd harmonics.
  tanh,

  /// Bram de Jong polynomial soft-clipping: `x * (1.5 - 0.5 * x^2)` for `|x| <= 1.0`.
  ///
  /// Computationally efficient, C1-continuous soft-clipper with a horizontal
  /// derivative at threshold and zero transcendental function overhead.
  cubic,

  /// Algebraic soft-clipper: `x / sqrt(1.0 + x^2)`.
  ///
  /// Gentle, progressive saturation curve with smooth dynamic compression.
  algebraic,

  /// Arctangent saturation: `(2 / pi) * atan((pi / 2) * x)`.
  ///
  /// Normalized unit-slope curve providing musical compression and warm harmonics.
  atan,

  /// Sinusoidal wavefolding: `sin((pi / 2) * x)`.
  ///
  /// Inverts and folds peaks inward when driven beyond the ceiling, producing
  /// metallic, harmonic-rich West Coast synthesis timbres.
  wavefold,
}

typedef SaturatorParams = ({
  double? drive,
  double? bias,
  double? mix,
  SaturationMode mode,
  bool dcBlock,
  double interpTime,
});

/// An [AudioNode] that provides non-linear saturation, waveshaping, and asymmetric
/// tube warmth.
///
/// Supports:
/// - **Drive**: Input amplification factor driving the signal into the non-linear curve.
/// - **Bias**: Asymmetric DC bias operating point (`[-1.0, 1.0]`) to inject musical even
///   harmonics (2nd, 4th - tube triode warmth). Crucially, the processor applies DC
///   correction so silence remains at 0.0 without DC offset.
/// - **Mix**: Parallel dry/wet blending (`0.0` = 100% dry, `0.5` = 50/50, `1.0` = 100% wet).
/// - **Multiple Modes**: [SaturationMode.tanh], [SaturationMode.cubic],
///   [SaturationMode.algebraic], [SaturationMode.atan], and [SaturationMode.wavefold].
/// - Audio-rate modulation for [drive], [bias], and [mix].
class Saturator({
  required final List<Outlet> channels,
  final ControlParam<double> drive = const .value(1.0),
  final ControlParam<double> bias = const .value(0.0),
  final ControlParam<double> mix = const .value(1.0),
  final SaturationMode mode = .tanh,
  final bool dcBlock = false,
  final double interpTime = 0.02,
}) extends AudioNode<SaturatorProcessor> {
  factory mono(
    Outlet input, {
    ControlParam<double> drive = const .value(1.0),
    ControlParam<double> bias = const .value(0.0),
    ControlParam<double> mix = const .value(1.0),
    SaturationMode mode = .tanh,
    bool dcBlock = false,
    double interpTime = 0.02,
  }) => Saturator(
    channels: [input],
    drive: drive,
    bias: bias,
    mix: mix,
    mode: mode,
    dcBlock: dcBlock,
    interpTime: interpTime,
  );

  factory stereo(
    Outlet leftInput,
    Outlet rightInput, {
    ControlParam<double> drive = const .value(1.0),
    ControlParam<double> bias = const .value(0.0),
    ControlParam<double> mix = const .value(1.0),
    SaturationMode mode = .tanh,
    bool dcBlock = false,
    double interpTime = 0.02,
  }) => Saturator(
    channels: [leftInput, rightInput],
    drive: drive,
    bias: bias,
    mix: mix,
    mode: mode,
    dcBlock: dcBlock,
    interpTime: interpTime,
  );

  /// Something like warm tube triode saturation with asymmetric bias.
  factory tube(
    Outlet input, {
    ControlParam<double> drive = const .value(2.0),
    ControlParam<double> bias = const .value(0.3),
    ControlParam<double> mix = const .value(1.0),
    bool dcBlock = true,
    double interpTime = 0.02,
  }) => .mono(
    input,
    drive: drive,
    bias: bias,
    mix: mix,
    mode: .cubic,
    dcBlock: dcBlock,
    interpTime: interpTime,
  );

  /// Something like analog tape saturation using hyperbolic tangent.
  factory tape(
    Outlet input, {
    ControlParam<double> drive = const .value(1.5),
    ControlParam<double> mix = const .value(1.0),
    bool dcBlock = true,
    double interpTime = 0.02,
  }) => .mono(
    input,
    drive: drive,
    bias: const .value(0.0),
    mix: mix,
    mode: .tanh,
    dcBlock: dcBlock,
    interpTime: interpTime,
  );

  static const driveInlet = 0;
  static const biasInlet = 1;
  static const mixInlet = 2;
  static const audioInletOffset = 3;

  int get numChannels => channels.length;

  @override
  List<Inlet> get inlets => [
    Inlet(node: this, index: driveInlet, source: drive.outletOrNull),
    Inlet(node: this, index: biasInlet, source: bias.outletOrNull),
    Inlet(node: this, index: mixInlet, source: mix.outletOrNull),
    for (int i = 0; i < channels.length; i++)
      Inlet(node: this, index: audioInletOffset + i, source: channels[i]),
  ];

  @override
  List<Outlet> get outlets =>
      List.generate(channels.length, (i) => Outlet(node: this, index: i));

  Outlet get outlet => outlets.first;
  Outlet get left => outlets[0];
  Outlet get right => outlets[1];

  @override
  SaturatorProcessor createProcessor() => SaturatorProcessor(
    numChannels: numChannels,
    drive: drive.valueOrNull,
    bias: bias.valueOrNull,
    mix: mix.valueOrNull,
    mode: mode,
    dcBlock: dcBlock,
    interpTime: interpTime,
  );

  @override
  List<Object?> get fixedProps => const [];

  @override
  List<Object?> get dynamicProps => [
    drive,
    bias,
    mix,
    mode,
    dcBlock,
    interpTime,
  ];

  @override
  SaturatorParams get params => (
    drive: drive.valueOrNull,
    bias: bias.valueOrNull,
    mix: mix.valueOrNull,
    mode: mode,
    dcBlock: dcBlock,
    interpTime: interpTime,
  );

  @override
  List<AudioNodeError> get errors => [
    if (channels.isEmpty)
      const AudioNodeParamError(
        param: 'channels',
        error: 'must have at least 1 channel',
      ),
    if (interpTime < 0)
      const AudioNodeParamError(
        param: 'interpTime',
        error: 'must be non-negative',
      ),
  ];
}

/// Processor implementing non-linear transfer curves, asymmetric bias, and dry/wet blending.
class SaturatorProcessor({
  required final int numChannels,
  var double? drive = 1.0,
  var double? bias = 0.0,
  var double? mix = 1.0,
  var SaturationMode mode = .tanh,
  var bool dcBlock = false,
  var double interpTime = 0.02,
}) with DcBlockMixin implements AudioProcessor {
  static const double _twoOverPi = 0.6366197723675814;
  static const double _halfPi = 1.5707963267948966;

  late final SmoothedValue _driveSmoother = SmoothedValue(drive ?? 1.0);
  late final SmoothedValue _mixSmoother = SmoothedValue(mix ?? 1.0);

  @override
  void update(Object params) {
    final p = params as SaturatorParams;
    final oldDrive = drive;
    final oldMix = mix;
    drive = p.drive;
    bias = p.bias;
    mix = p.mix;
    mode = p.mode;
    dcBlock = p.dcBlock;
    interpTime = p.interpTime;

    if (p.drive != null) {
      if (oldDrive == null || interpTime <= 0.0) {
        _driveSmoother.snapTo(p.drive!);
      } else {
        _driveSmoother.setTarget(p.drive!);
      }
    }

    if (p.mix != null) {
      if (oldMix == null || interpTime <= 0.0) {
        _mixSmoother.snapTo(p.mix!);
      } else {
        _mixSmoother.setTarget(p.mix!);
      }
    }
  }

  @pragma('vm:prefer-inline')
  static double _shapeSample(double x, SaturationMode mode) {
    switch (mode) {
      case .tanh:
        if (x > 20.0) return 1.0;
        if (x < -20.0) return -1.0;
        final e2x = math.exp(2.0 * x);
        return (e2x - 1.0) / (e2x + 1.0);
      case .cubic:
        if (x <= -1.0) return -1.0;
        if (x >= 1.0) return 1.0;
        return x * (1.5 - 0.5 * x * x);
      case .algebraic:
        return x / math.sqrt(1.0 + x * x);
      case .atan:
        return _twoOverPi * math.atan(_halfPi * x);
      case .wavefold:
        return math.sin(_halfPi * x);
    }
  }

  @override
  void process(
    ProcessContext context,
    List<Float32List> inputs,
    List<Float32List> outputs,
  ) {
    final length = context.vectorSize;

    _driveSmoother.configure(
      sampleRate: context.sampleRate.toDouble(),
      rampTime: interpTime,
    );
    _mixSmoother.configure(
      sampleRate: context.sampleRate.toDouble(),
      rampTime: interpTime,
    );

    final staticDrive = drive;
    final staticBias = bias;
    final staticMix = mix;

    final driveBuf = staticDrive == null ? inputs[Saturator.driveInlet] : null;
    final biasBuf = staticBias == null ? inputs[Saturator.biasInlet] : null;
    final mixBuf = staticMix == null ? inputs[Saturator.mixInlet] : null;

    final isStaticDrive = driveBuf == null && staticDrive != null;
    final isStaticMix = mixBuf == null && staticMix != null;
    final isDriveSettled = _driveSmoother.isSettled;
    final isMixSettled = _mixSmoother.isSettled;

    // Fast path: static scalar parameters AND smoothers are settled
    if (isStaticDrive &&
        isDriveSettled &&
        biasBuf == null &&
        isStaticMix &&
        isMixSettled) {
      _processStatic(
        inputs: inputs,
        outputs: outputs,
        length: length,
        drive: _driveSmoother.current,
        bias: staticBias ?? 0.0,
        mix: _mixSmoother.current,
      );
    } else {
      _processModulated(
        inputs: inputs,
        outputs: outputs,
        length: length,
        driveBuf: driveBuf,
        biasBuf: biasBuf,
        mixBuf: mixBuf,
        isStaticDrive: isStaticDrive,
        isDriveSettled: isDriveSettled,
        isStaticMix: isStaticMix,
        isMixSettled: isMixSettled,
        defaultDrive: (isStaticDrive && isDriveSettled)
            ? _driveSmoother.current
            : (staticDrive ?? 1.0),
        defaultBias: staticBias ?? 0.0,
        defaultMix: (isStaticMix && isMixSettled)
            ? _mixSmoother.current
            : (staticMix ?? 1.0),
      );
    }

    if (dcBlock) {
      final sr = context.sampleRate.toDouble();
      for (int c = 0; c < numChannels; c++) {
        applyDcBlock(outputs[c], c, length, sampleRate: sr);
      }
    }
  }

  void _processStatic({
    required List<Float32List> inputs,
    required List<Float32List> outputs,
    required int length,
    required double drive,
    required double bias,
    required double mix,
  }) {
    final activeMode = mode;
    final isFullWet = mix >= 1.0;
    final dcOffset = bias == 0.0 ? 0.0 : _shapeSample(bias, activeMode);
    final dryGain = isFullWet ? 0.0 : linearDry(mix);
    final wetGain = isFullWet ? 1.0 : linearWet(mix);

    for (int c = 0; c < numChannels; c++) {
      final inBuf = inputs[Saturator.audioInletOffset + c];
      final outBuf = outputs[c];
      switch (activeMode) {
        case .tanh:
          for (int i = 0; i < length; i++) {
            final dry = inBuf[i];
            final x = dry * drive + bias;
            final double shaped;
            if (x > 20.0) {
              shaped = 1.0;
            } else if (x < -20.0) {
              shaped = -1.0;
            } else {
              final e2x = math.exp(2.0 * x);
              shaped = (e2x - 1.0) / (e2x + 1.0);
            }
            final wet = shaped - dcOffset;
            outBuf[i] = isFullWet ? wet : dry * dryGain + wet * wetGain;
          }
        case .cubic:
          for (int i = 0; i < length; i++) {
            final dry = inBuf[i];
            final x = dry * drive + bias;
            final double shaped;
            if (x <= -1.0) {
              shaped = -1.0;
            } else if (x >= 1.0) {
              shaped = 1.0;
            } else {
              shaped = x * (1.5 - 0.5 * x * x);
            }
            final wet = shaped - dcOffset;
            outBuf[i] = isFullWet ? wet : dry * dryGain + wet * wetGain;
          }
        case .algebraic:
          for (int i = 0; i < length; i++) {
            final dry = inBuf[i];
            final x = dry * drive + bias;
            final wet = (x / math.sqrt(1.0 + x * x)) - dcOffset;
            outBuf[i] = isFullWet ? wet : dry * dryGain + wet * wetGain;
          }
        case .atan:
          for (int i = 0; i < length; i++) {
            final dry = inBuf[i];
            final wet =
                (_twoOverPi * math.atan(_halfPi * (dry * drive + bias))) -
                dcOffset;
            outBuf[i] = isFullWet ? wet : dry * dryGain + wet * wetGain;
          }
        case .wavefold:
          for (int i = 0; i < length; i++) {
            final dry = inBuf[i];
            final wet = math.sin(_halfPi * (dry * drive + bias)) - dcOffset;
            outBuf[i] = isFullWet ? wet : dry * dryGain + wet * wetGain;
          }
      }
    }
  }

  void _processModulated({
    required List<Float32List> inputs,
    required List<Float32List> outputs,
    required int length,
    required Float32List? driveBuf,
    required Float32List? biasBuf,
    required Float32List? mixBuf,
    required bool isStaticDrive,
    required bool isDriveSettled,
    required bool isStaticMix,
    required bool isMixSettled,
    required double defaultDrive,
    required double defaultBias,
    required double defaultMix,
  }) {
    final activeMode = mode;
    for (int i = 0; i < length; i++) {
      final d = driveBuf != null
          ? driveBuf[i]
          : (isStaticDrive && !isDriveSettled
                ? _driveSmoother.next()
                : defaultDrive);
      final b = biasBuf != null ? biasBuf[i] : defaultBias;
      final m = mixBuf != null
          ? mixBuf[i]
          : (isStaticMix && !isMixSettled ? _mixSmoother.next() : defaultMix);

      final dcOffset = b == 0.0 ? 0.0 : _shapeSample(b, activeMode);
      final clamped = m.fastClamp(0.0, 1.0);
      final dryGain = m >= 1.0 ? 0.0 : 1.0 - clamped;
      final wetGain = m >= 1.0 ? 1.0 : clamped;

      for (int c = 0; c < numChannels; c++) {
        final inBuf = inputs[Saturator.audioInletOffset + c];
        final outBuf = outputs[c];
        final x = inBuf[i];
        final wet = _shapeSample(x * d + b, activeMode) - dcOffset;
        outBuf[i] = m >= 1.0 ? wet : x * dryGain + wet * wetGain;
      }
    }
  }
}

extension OutletSaturatorExtension on Outlet {
  /// Applies non-linear saturation / waveshaping to this outlet.
  Saturator saturate({
    ControlParam<double> drive = const .value(1.0),
    ControlParam<double> bias = const .value(0.0),
    ControlParam<double> mix = const .value(1.0),
    SaturationMode mode = .tanh,
    bool dcBlock = false,
    double interpTime = 0.02,
  }) => Saturator.mono(
    this,
    drive: drive,
    bias: bias,
    mix: mix,
    mode: mode,
    dcBlock: dcBlock,
    interpTime: interpTime,
  );
}
