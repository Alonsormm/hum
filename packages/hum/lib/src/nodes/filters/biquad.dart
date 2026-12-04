import 'dart:math' as math;
import 'dart:typed_data';

import 'package:hum/hum.dart';

// References:
// - Andy Simper (Cytomic), "Solving the continuous SVF equations using
//   trapezoidal integration and equivalent currents":
//   https://cytomic.com/files/dsp/SvfLinearTrapOptimised2.pdf
// - Robert Bristow-Johnson, "Audio EQ Cookbook" (used as the reference for the
//   target responses; see test/biquad_test.dart).

// TODO: fast approximations of tan / pow for audio-rate modulation, once
// benchmarked. `updateInterval` is the current mitigation.

/// The response shape of a [BiquadFilter].
///
/// Which of `frequency`, `q` and `gainDb` a mode uses:
///
/// | mode        | `frequency`        | `q`                  | `gainDb` |
/// |-------------|--------------------|----------------------|----------|
/// | lowpass     | cutoff             | resonance            | ignored  |
/// | highpass    | cutoff             | resonance            | ignored  |
/// | bandpass    | centre             | selectivity          | ignored  |
/// | notch       | centre             | notch width          | ignored  |
/// | allpass     | 90 degree point    | phase-slope sharpness| ignored  |
/// | peaking     | centre             | bell width           | used     |
/// | lowShelf    | shelf midpoint     | shelf steepness      | used     |
/// | highShelf   | shelf midpoint     | shelf steepness      | used     |
enum BiquadMode {
  /// 12 dB/octave low-pass. `q = 1/sqrt(2)` (the default) is maximally flat
  /// (Butterworth); higher values add a resonant peak at the cutoff.
  lowpass,

  /// 12 dB/octave high-pass. See [lowpass] for `q`.
  highpass,

  /// Band-pass with constant 0 dB gain at the centre frequency. Higher `q`
  /// narrows the band.
  bandpass,

  /// Notch (band-reject): unity gain everywhere except a null at the centre
  /// frequency. Higher `q` narrows the notch.
  notch,

  /// Second-order all-pass: unity magnitude at all frequencies, with a phase
  /// shift of 180 degrees at `frequency` (-90 degrees relative to the extremes).
  /// Higher `q` makes the phase transition sharper. Useful for phasers,
  /// dispersion and phase correction.
  allpass,

  /// Peaking (bell) EQ: boosts or cuts by `gainDb` around `frequency`, with
  /// unity gain far from it. Higher `q` narrows the bell. At `gainDb == 0` it
  /// is transparent.
  peaking,

  /// Low shelf: boosts or cuts everything below `frequency` by `gainDb` (the
  /// shelf's midpoint is at `frequency`, i.e. half the gain in dB). Gain is
  /// unity far above the shelf. Higher `q` gives a steeper transition, which
  /// overshoots slightly around the corner.
  lowShelf,

  /// High shelf: the mirror image of [lowShelf].
  highShelf,
}

typedef BiquadFilterParams = ({
  double? frequency,
  double? q,
  double? gainDb,
  BiquadMode mode,
  double interpTime,
  int updateInterval,
});

/// A second-order (biquad) filter covering the usual EQ and phase-shaping
/// responses, selected with [mode]: low/high-pass, band-pass, notch, all-pass,
/// peaking bell, and low/high shelf. See [BiquadMode] for what each mode does
/// with the parameters.
///
/// This is the building block for parametric EQs, tone controls, tilt EQs and
/// crossovers (cascade two with a [BiquadMode.lowpass] / [BiquadMode.highpass]
/// pair for a 24 dB/octave slope). For simple one-pole slopes use [OnePole]; if
/// you want several simultaneous outputs (LP/BP/HP) from one filter, use
/// [SvfFilter].
///
/// Internally this is a Cytomic/Simper trapezoidal-integrator state variable
/// filter with the standard bell/shelf mixing coefficients. For identical
/// parameters its magnitude response matches the corresponding Audio EQ
/// Cookbook biquad, but it stays well-behaved under fast modulation.
///
/// ## Parameters
/// - **`frequency`**: Corner/centre frequency in Hz. Clamped to
///   `[1, 0.49 * sampleRate]`. Static values are smoothed (linearly in Hz) over
///   [interpTime]; a signal is used per-sample.
/// - **`q`**: Quality factor, clamped to `[0.01, 100]`. The default `1/sqrt(2)`
///   gives a maximally flat low/high-pass. See [BiquadMode] for its role in
///   each mode.
/// - **`gainDb`**: Boost/cut in decibels for [BiquadMode.peaking],
///   [BiquadMode.lowShelf] and [BiquadMode.highShelf], clamped to
///   `[-60, +60]`. Ignored by other modes. Smoothed in the dB domain.
/// - **`mode`**: The response shape. It can be changed at any time; the filter
///   state is kept, so switching is click-free apart from the inevitable
///   change of response.
/// - **`interpTime`**: Smoothing time in seconds for static parameter changes.
/// - **`updateInterval`**: Only matters while a parameter is changing
///   (signal-driven, or a static value gliding to a new target). The
///   coefficients need transcendental functions (`tan`, `pow`), so they are
///   recomputed every `updateInterval` samples and held in between. `1` (the
///   default) is exact and recomputes every sample. Values like `8`-`32` cut
///   the cost of audio-rate modulation considerably with little audible
///   difference for smooth modulators. When no parameter is changing the
///   coefficients are computed once per block regardless.
///
/// ## Channels
/// [channels] holds one input per channel, and there is one output per input.
/// All channels share the same parameters (and coefficients), each with its own
/// filter state. Use [BiquadFilter.mono] or [BiquadFilter.stereo], or the
/// `Outlet` extensions such as `outlet.peaking(...)`.
///
/// ## Example
/// ```dart
/// // +4 dB bell at 3 kHz.
/// final eq = osc.outlet.peaking(frequency: .value(3000), gainDb: .value(4));
/// // 24 dB/oct low-pass.
/// final lp = osc.outlet.biquad(mode: .lowpass, frequency: .value(800))
///     .outlet.biquad(mode: .lowpass, frequency: .value(800));
/// ```
class BiquadFilter({
  required final List<Outlet> channels,
  final ControlParam<double> frequency = const .value(1000.0),
  final ControlParam<double> q = const .value(_defaultQ),
  final ControlParam<double> gainDb = const .value(0.0),
  final BiquadMode mode = .lowpass,
  final double interpTime = 0.02,
  final int updateInterval = 1,
}) extends AudioNode<BiquadFilterProcessor> {
  /// `1 / sqrt(2)`: maximally flat (Butterworth) low/high-pass.
  static const double _defaultQ = 0.7071067811865476;

  /// Creates a mono [BiquadFilter].
  factory mono({
    required Outlet input,
    ControlParam<double> frequency = const .value(1000.0),
    ControlParam<double> q = const .value(_defaultQ),
    ControlParam<double> gainDb = const .value(0.0),
    BiquadMode mode = .lowpass,
    double interpTime = 0.02,
    int updateInterval = 1,
  }) => BiquadFilter(
    channels: [input],
    frequency: frequency,
    q: q,
    gainDb: gainDb,
    mode: mode,
    interpTime: interpTime,
    updateInterval: updateInterval,
  );

  /// Creates a stereo [BiquadFilter] with shared parameters.
  factory stereo({
    required Outlet leftInput,
    required Outlet rightInput,
    ControlParam<double> frequency = const .value(1000.0),
    ControlParam<double> q = const .value(_defaultQ),
    ControlParam<double> gainDb = const .value(0.0),
    BiquadMode mode = .lowpass,
    double interpTime = 0.02,
    int updateInterval = 1,
  }) => BiquadFilter(
    channels: [leftInput, rightInput],
    frequency: frequency,
    q: q,
    gainDb: gainDb,
    mode: mode,
    interpTime: interpTime,
    updateInterval: updateInterval,
  );

  int get numChannels => channels.length;

  static const frequencyInlet = 0;
  static const qInlet = 1;
  static const gainDbInlet = 2;
  static const audioInletOffset = 3;

  @override
  List<Inlet> get inlets => [
    Inlet(node: this, index: frequencyInlet, source: frequency.outletOrNull),
    Inlet(node: this, index: qInlet, source: q.outletOrNull),
    Inlet(node: this, index: gainDbInlet, source: gainDb.outletOrNull),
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
  BiquadFilterProcessor createProcessor() => BiquadFilterProcessor(
    numChannels: numChannels,
    frequency: frequency.valueOrNull,
    q: q.valueOrNull,
    gainDb: gainDb.valueOrNull,
    mode: mode,
    interpTime: interpTime,
    updateInterval: updateInterval,
  );

  @override
  BiquadFilterParams get params => (
    frequency: frequency.valueOrNull,
    q: q.valueOrNull,
    gainDb: gainDb.valueOrNull,
    mode: mode,
    interpTime: interpTime,
    updateInterval: updateInterval,
  );

  @override
  List<AudioNodeError> get errors => [
    if (channels.isEmpty)
      const AudioNodeParamError(
        param: 'channels',
        error: 'must have at least 1 channel',
      ),
    if (frequency.valueOrNull != null && frequency.valueOrNull! <= 0.0)
      const AudioNodeParamError(param: 'frequency', error: 'must be positive'),
    if (q.valueOrNull != null && q.valueOrNull! <= 0.0)
      const AudioNodeParamError(param: 'q', error: 'must be positive'),
    if (interpTime < 0.0)
      const AudioNodeParamError(
        param: 'interpTime',
        error: 'must be non-negative',
      ),
    if (updateInterval < 1)
      const AudioNodeParamError(
        param: 'updateInterval',
        error: 'must be at least 1',
      ),
  ];

  @override
  List<Object?> get fixedProps => [channels.length];

  @override
  List<Object?> get dynamicProps => [
    frequency,
    q,
    gainDb,
    mode,
    interpTime,
    updateInterval,
  ];
}

/// Real-time processor for [BiquadFilter].
///
/// ## Algorithm
/// A topology-preserving-transform (TPT) state variable filter, per Cytomic.
/// For each sample `v0` and per-channel integrator states `ic1eq`, `ic2eq`:
///
///     v3  = v0 - ic2eq
///     v1  = a1 * ic1eq + a2 * v3          // band-pass signal
///     v2  = ic2eq + a2 * ic1eq + a3 * v3  // low-pass signal
///     ic1eq = 2 * v1 - ic1eq
///     ic2eq = 2 * v2 - ic2eq
///     out = m0 * v0 + m1 * v1 + m2 * v2
///
/// with `g = tan(pi * f / sr)`, `a1 = 1 / (1 + g * (g + k))`, `a2 = g * a1`,
/// `a3 = g * a2`. Every mode uses this one loop; the mode only chooses `k`,
/// (possibly a modified) `g` and the output mix `m0..m2` (see [_computeCoeffs]).
/// Mode-specific gains use `A = 10^(gainDb / 40)`.
///
/// ## Processing paths
/// - **Static** (no signal inputs and all smoothers settled): coefficients are
///   computed once per block, and the loop is channel-outer / sample-inner with
///   the states held in locals.
/// - **Dynamic** (any signal-driven parameter, or a smoother still gliding):
///   parameters are read per sample (smoothers must advance every sample),
///   coefficients are recomputed every [updateInterval] samples
///   (`_countdown` carries the phase across blocks), and the loop is
///   sample-outer / channel-inner because the coefficients are shared by all
///   channels.
///
/// State is `Float64` and flushed to zero below `1e-15` at the end of each
/// block to avoid denormal slowdowns.
class BiquadFilterProcessor({
  required final int numChannels,
  var double? frequency = 1000.0,
  var double? q = BiquadFilter._defaultQ,
  var double? gainDb = 0.0,
  var BiquadMode mode = .lowpass,
  var double interpTime = 0.02,
  var int updateInterval = 1,
}) implements AudioProcessor {
  final Float64List _ic1 = Float64List(numChannels);
  final Float64List _ic2 = Float64List(numChannels);

  final SmoothedValue _freqSmoother = SmoothedValue(frequency ?? 1000.0);
  final SmoothedValue _qSmoother = SmoothedValue(
    q ?? BiquadFilter._defaultQ,
  );
  final SmoothedValue _gainSmoother = SmoothedValue(gainDb ?? 0.0);

  // Current coefficients, written by _computeCoeffs.
  double _a1 = 0.0;
  double _a2 = 0.0;
  double _a3 = 0.0;
  double _m0 = 1.0;
  double _m1 = 0.0;
  double _m2 = 0.0;

  // Samples remaining until the next coefficient update (dynamic path only).
  int _countdown = 0;

  @override
  void update(Object params) {
    final p = params as BiquadFilterParams;
    final oldFreq = frequency;
    final oldQ = q;
    final oldGain = gainDb;

    if (mode != p.mode) {
      _countdown = 0;
    }

    frequency = p.frequency;
    q = p.q;
    gainDb = p.gainDb;
    mode = p.mode;
    interpTime = p.interpTime;
    updateInterval = p.updateInterval;

    _updateSmoother(_freqSmoother, oldFreq, p.frequency);
    _updateSmoother(_qSmoother, oldQ, p.q);
    _updateSmoother(_gainSmoother, oldGain, p.gainDb);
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

  /// `A = 10^(gainDb / 40)` with `gainDb` clamped to `[-60, 60]`.
  @pragma('vm:prefer-inline')
  static double _ampFromDb(double gainDbRaw) =>
      math.pow(10.0, gainDbRaw.fastClamp(-60.0, 60.0) / 40.0).toDouble();

  /// Computes `_a1.._a3` and `_m0.._m2` for the current [mode].
  ///
  /// Inputs are clamped here so callers can pass raw (e.g. signal) values:
  /// `freq` to `[1, maxFreq]`, `qRaw` to `[0.01, 100]`, `gainDbRaw` to
  /// `[-60, 60]`.
  ///
  /// Mixes (output = `m0 * v0 + m1 * v1 + m2 * v2`, `v1` band, `v2` low):
  ///
  /// | mode      | g          | k       | m0 | m1         | m2    |
  /// |-----------|------------|---------|----|------------|-------|
  /// | lowpass   | g          | 1/Q     | 0  | 0          | 1     |
  /// | bandpass  | g          | 1/Q     | 0  | k          | 0     |
  /// | highpass  | g          | 1/Q     | 1  | -k         | -1    |
  /// | notch     | g          | 1/Q     | 1  | -k         | 0     |
  /// | allpass   | g          | 1/Q     | 1  | -2k        | 0     |
  /// | peaking   | g          | 1/(Q*A) | 1  | k(A^2 - 1) | 0     |
  /// | lowShelf  | g / sqrt A | 1/Q     | 1  | k(A - 1)   | A^2-1 |
  /// | highShelf | g * sqrt A | 1/Q     | A^2| k(1 - A)A  | 1-A^2 |
  ///
  /// (`bandpass` uses `k * v1` rather than `v1` so its centre gain is 0 dB
  /// instead of `Q`.)
  void _computeCoeffs(
    double freq,
    double qRaw,
    double gainDbRaw,
    double piOverSr,
    double maxFreq,
  ) {
    final f = freq.fastClamp(1.0, maxFreq);
    final qv = qRaw.fastClamp(0.01, 100.0);
    var g = math.tan(piOverSr * f);
    var k = 1.0 / qv;
    double m0, m1, m2;

    switch (mode) {
      case .lowpass:
        m0 = 0.0;
        m1 = 0.0;
        m2 = 1.0;
      case .bandpass:
        m0 = 0.0;
        m1 = k;
        m2 = 0.0;
      case .highpass:
        m0 = 1.0;
        m1 = -k;
        m2 = -1.0;
      case .notch:
        m0 = 1.0;
        m1 = -k;
        m2 = 0.0;
      case .allpass:
        m0 = 1.0;
        m1 = -2.0 * k;
        m2 = 0.0;
      case .peaking:
        final a = _ampFromDb(gainDbRaw);
        k = 1.0 / (qv * a);
        m0 = 1.0;
        m1 = k * (a * a - 1.0);
        m2 = 0.0;
      case .lowShelf:
        final a = _ampFromDb(gainDbRaw);
        g /= math.sqrt(a);
        m0 = 1.0;
        m1 = k * (a - 1.0);
        m2 = a * a - 1.0;
      case .highShelf:
        final a = _ampFromDb(gainDbRaw);
        g *= math.sqrt(a);
        m0 = a * a;
        m1 = k * (1.0 - a) * a;
        m2 = 1.0 - a * a;
    }

    final a1 = 1.0 / (1.0 + g * (g + k));
    final a2 = g * a1;
    _a1 = a1;
    _a2 = a2;
    _a3 = g * a2;
    _m0 = m0;
    _m1 = m1;
    _m2 = m2;
  }

  @override
  void process(
    ProcessContext context,
    List<Float32List> inputs,
    List<Float32List> outputs,
  ) {
    final length = context.vectorSize;
    final sampleRate = context.sampleRate.toDouble();
    final piOverSr = math.pi / sampleRate;
    final maxFreq = sampleRate * 0.49;
    final n = _ic1.length;
    const offset = BiquadFilter.audioInletOffset;

    _freqSmoother.configure(sampleRate: sampleRate, rampTime: interpTime);
    _qSmoother.configure(sampleRate: sampleRate, rampTime: interpTime);
    _gainSmoother.configure(sampleRate: sampleRate, rampTime: interpTime);

    // A null static value means the parameter is signal-driven.
    final Float32List? freqBuf = frequency == null
        ? inputs[BiquadFilter.frequencyInlet]
        : null;
    final Float32List? qBuf = q == null ? inputs[BiquadFilter.qInlet] : null;
    final Float32List? gainBuf = gainDb == null
        ? inputs[BiquadFilter.gainDbInlet]
        : null;

    final bool isDynamic =
        freqBuf != null ||
        qBuf != null ||
        gainBuf != null ||
        !_freqSmoother.isSettled ||
        !_qSmoother.isSettled ||
        !_gainSmoother.isSettled;

    // TODO: cache coeffs?
    if (!isDynamic) {
      // Static path: one coefficient computation for the whole block.
      _computeCoeffs(
        _freqSmoother.current,
        _qSmoother.current,
        _gainSmoother.current,
        piOverSr,
        maxFreq,
      );
      final a1 = _a1, a2 = _a2, a3 = _a3;
      final m0 = _m0, m1 = _m1, m2 = _m2;

      for (int c = 0; c < n; c++) {
        final inBuf = inputs[offset + c];
        final outBuf = outputs[c];
        double ic1 = _ic1[c];
        double ic2 = _ic2[c];

        for (int i = 0; i < length; i++) {
          final v0 = inBuf[i];
          final v3 = v0 - ic2;
          final v1 = a1 * ic1 + a2 * v3;
          final v2 = ic2 + a2 * ic1 + a3 * v3;
          ic1 = 2.0 * v1 - ic1;
          ic2 = 2.0 * v2 - ic2;
          outBuf[i] = m0 * v0 + m1 * v1 + m2 * v2;
        }

        _ic1[c] = ic1.abs() < 1e-15 ? 0.0 : ic1;
        _ic2[c] = ic2.abs() < 1e-15 ? 0.0 : ic2;
      }

      // Make the next dynamic block start with a fresh coefficient update.
      _countdown = 0;
      return;
    }

    // Dynamic path.
    int countdown = _countdown;
    final interval = updateInterval < 1 ? 1 : updateInterval;
    double a1 = _a1, a2 = _a2, a3 = _a3;
    double m0 = _m0, m1 = _m1, m2 = _m2;

    for (int i = 0; i < length; i++) {
      // Smoothers advance every sample, even if coefficients are held.
      final double f = freqBuf != null ? freqBuf[i] : _freqSmoother.next();
      final double qv = qBuf != null ? qBuf[i] : _qSmoother.next();
      final double gdb = gainBuf != null ? gainBuf[i] : _gainSmoother.next();

      if (countdown <= 0) {
        _computeCoeffs(f, qv, gdb, piOverSr, maxFreq);
        a1 = _a1;
        a2 = _a2;
        a3 = _a3;
        m0 = _m0;
        m1 = _m1;
        m2 = _m2;
        countdown = interval;
      }
      countdown--;

      for (int c = 0; c < n; c++) {
        final double ic1 = _ic1[c];
        final double ic2 = _ic2[c];
        final double v0 = inputs[offset + c][i];
        final double v3 = v0 - ic2;
        final double v1 = a1 * ic1 + a2 * v3;
        final double v2 = ic2 + a2 * ic1 + a3 * v3;
        _ic1[c] = 2.0 * v1 - ic1;
        _ic2[c] = 2.0 * v2 - ic2;
        outputs[c][i] = m0 * v0 + m1 * v1 + m2 * v2;
      }
    }

    _countdown = countdown;
    for (int c = 0; c < n; c++) {
      if (_ic1[c].abs() < 1e-15) _ic1[c] = 0.0;
      if (_ic2[c].abs() < 1e-15) _ic2[c] = 0.0;
    }
  }
}

extension BiquadFilterOutletExtension on Outlet {
  /// Routes this outlet through a mono [BiquadFilter] with the given [mode].
  BiquadFilter biquad({
    BiquadMode mode = .lowpass,
    ControlParam<double> frequency = const .value(1000.0),
    ControlParam<double> q = const .value(BiquadFilter._defaultQ),
    ControlParam<double> gainDb = const .value(0.0),
    double interpTime = 0.02,
    int updateInterval = 1,
  }) => .mono(
    input: this,
    mode: mode,
    frequency: frequency,
    q: q,
    gainDb: gainDb,
    interpTime: interpTime,
    updateInterval: updateInterval,
  );

  /// Peaking (bell) EQ: boost/cut by [gainDb] around [frequency].
  BiquadFilter peaking({
    required ControlParam<double> frequency,
    ControlParam<double> gainDb = const .value(0.0),
    ControlParam<double> q = const .value(1.0),
    double interpTime = 0.02,
    int updateInterval = 1,
  }) => biquad(
    mode: .peaking,
    frequency: frequency,
    q: q,
    gainDb: gainDb,
    interpTime: interpTime,
    updateInterval: updateInterval,
  );

  /// Low shelf: boost/cut by [gainDb] below [frequency].
  BiquadFilter lowShelf({
    required ControlParam<double> frequency,
    ControlParam<double> gainDb = const .value(0.0),
    ControlParam<double> q = const .value(BiquadFilter._defaultQ),
    double interpTime = 0.02,
    int updateInterval = 1,
  }) => biquad(
    mode: .lowShelf,
    frequency: frequency,
    q: q,
    gainDb: gainDb,
    interpTime: interpTime,
    updateInterval: updateInterval,
  );

  /// High shelf: boost/cut by [gainDb] above [frequency].
  BiquadFilter highShelf({
    required ControlParam<double> frequency,
    ControlParam<double> gainDb = const .value(0.0),
    ControlParam<double> q = const .value(BiquadFilter._defaultQ),
    double interpTime = 0.02,
    int updateInterval = 1,
  }) => biquad(
    mode: .highShelf,
    frequency: frequency,
    q: q,
    gainDb: gainDb,
    interpTime: interpTime,
    updateInterval: updateInterval,
  );
}
