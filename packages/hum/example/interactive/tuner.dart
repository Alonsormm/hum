// Simple guitar tuner.

// You need SoX installed with `sox` or ffmpeg installed with `ffmpeg` in path.

import 'dart:async';
import 'dart:convert' show jsonDecode;
import 'dart:io' show Platform, Process, exit, stderr, stdin, stdout;

import 'package:args/args.dart';
import 'package:hum/hum.dart';
import 'package:hum/io.dart';

import '../harness.dart' show hasExecutable;

final parser = ArgParser()
  ..addOption(
    'input',
    abbr: 'i',
    allowed: ['auto', 'sox', 'ffmpeg'],
    defaultsTo: 'auto',
    help: 'Audio input backend (auto prefers sox, falls back to ffmpeg)',
  )
  ..addOption(
    'device',
    abbr: 'd',
    help: 'Audio input device name or ID (run --devices to list)',
  )
  ..addFlag(
    'devices',
    negatable: false,
    help: 'List available audio input devices and exit',
  )
  ..addFlag(
    'help',
    abbr: 'h',
    negatable: false,
    help: 'Show help message',
  );

final _pitchSmoother = _PitchSmoother(
  holdDuration: const Duration(milliseconds: 400),
  alpha: 0.25,
);
AutocorrelationReading? _autocorrReading;
MeterReading? _meterReading;
double _rawClarity = 0.0;

void main(List<String> args) async {
  final results = parser.parse(args);

  if (results['help'] == true) {
    stdout.writeln('Interactive Guitar Tuner');
    stdout.writeln(parser.usage);
    exit(0);
  }

  final inputMode = results.option('input')!;
  final device = results.option('device');

  if (results['devices'] == true) {
    await _listDevices(inputMode);
    exit(0);
  }

  final sr = 44100, vs = 64;

  SubprocessSource createSoxSource() => device != null
      ? SubprocessSource.sox(
          sampleRate: sr,
          inputType: _soxInputType(),
          input: device,
        )
      : SubprocessSource.sox(sampleRate: sr);

  SubprocessSource createFfmpegSource() {
    final ffmpegInput = device == null
        ? ':0'
        : (device.startsWith(':') ? device : ':$device');
    return SubprocessSource.ffmpeg(sampleRate: sr, input: ffmpegInput);
  }

  final SubprocessSource source;
  switch (inputMode) {
    case 'sox':
      source = createSoxSource();
    case 'ffmpeg':
      // TODO: figure out why ffmpeg isn't working well
      source = createFfmpegSource();
    default:
      if (await hasExecutable('sox')) {
        source = createSoxSource();
      } else if (await hasExecutable('ffmpeg')) {
        source = createFfmpegSource();
      } else {
        stderr.writeln(
          'No supported audio capture tool found on PATH (checked "sox" and "ffmpeg").\n'
          'Please install sox or ffmpeg.',
        );
        exit(1);
      }
  }

  final context = ProcessContext(sampleRate: sr, vectorSize: vs);
  final host = await IsolateAudioHost.spawn(context: context);

  // Band-limit mic input (70 Hz – 1000 Hz) to strip room rumble, DC offset,
  // and high-frequency pick/air noise before pitch detection.
  final hpf = SvfFilter(
    input: source.outlet,
    cutoff: const .value(70.0),
  ).highpass;
  final lpf = SvfFilter(
    input: hpf,
    cutoff: const .value(1000.0),
  ).lowpass;

  final meter = Meter.mono(input: lpf);

  final yin = PitchDetector(
    input: meter.outlet,
    minRms: (-60).db,
    windowSize: 1024,
    hopSize: 256,
    minFrequency: 70.0,
    maxFrequency: 600.0,
    threshold: 0.15,
  );
  final autocorrelation = Autocorrelation(input: yin.audio);
  final out = Out.mono(autocorrelation.outlet);

  final diagnostics = host.setGraph(root: out);

  if (diagnostics.isNotEmpty) {
    for (final d in diagnostics) {
      stdout.writeln(d);
    }
    exit(1);
  }

  final meterTelemetry = host.telemetryOf(meter)!;
  final yinTelemetry = host.telemetryOf(yin)!;
  final autocorrTelemetry = host.telemetryOf(autocorrelation)!;

  meterTelemetry.stream.listen((reading) => _meterReading = reading);
  yinTelemetry.stream.listen((reading) {
    _rawClarity = reading.clarity;
    _pitchSmoother.add(reading);
  });
  autocorrTelemetry.stream.listen((reading) => _autocorrReading = reading);

  // Start playback with no input (because it's using subprocess)
  // and no output because it's a no output graph.
  await host.startPlayback();

  final oldLineMode = stdin.lineMode;
  final oldEchoMode = stdin.echoMode;
  stdin.lineMode = false;
  stdin.echoMode = false;
  stdout.write('\x1b[?1049h\x1b[?25l');

  final completer = Completer<void>();

  void render() {
    final buf = StringBuffer();
    buf.write('\x1b[H'); // Move cursor to top-left (1, 1)

    void line(String text) =>
        buf.writeln('$text\x1b[K'); // Clear line to the right

    final pitch = _pitchSmoother.current();

    final header = device != null ? '  Tuner ($device)' : '  Tuner';
    line(header);
    line('');
    if (pitch != null) {
      final sign = pitch.cents >= 0 ? '+' : '';
      final status = pitch.isLive ? '' : ' (held)';
      line('  Frequency: ${pitch.frequency.toStringAsFixed(2)} Hz$status');
      line('  Note:      ${pitch.note.name}');
      line('  Cents:     $sign${pitch.cents.toStringAsFixed(1)} c');
      line('  Clarity:   ${(pitch.clarity * 100).toStringAsFixed(0)}%');
    } else {
      line('  Frequency: --');
      line('  Note:      --');
      line('  Cents:     --');
      line('  Clarity:   ${(_rawClarity * 100).toStringAsFixed(0)}%');
    }
    line('');
    final rmsDb = _meterReading?.rmsDb ?? -120.0;
    final peakDb = _meterReading?.peakDb ?? -120.0;
    line(
      '  Level:     RMS ${rmsDb.toStringAsFixed(1)} dB  (Peak ${peakDb.toStringAsFixed(1)} dB)',
    );
    line(
      '  Autocorrelation: ${_autocorrReading?.frequency.toStringAsFixed(2) ?? '--'} Hz',
    );

    stdout.write(buf.toString());
  }

  void handleInput(List<int> codeUnits) {
    if (completer.isCompleted) return;
    switch (codeUnits) {
      case [113] || [81]: // q/Q: exit
        completer.complete();
        return;
    }
  }

  render();
  final stdinSub = stdin.listen(handleInput);
  final renderTimer = Timer.periodic(
    const Duration(milliseconds: 50),
    (_) => render(),
  );

  try {
    await completer.future;
  } finally {
    renderTimer.cancel();
    stdin.lineMode = oldLineMode;
    stdin.echoMode = oldEchoMode;
    await stdinSub.cancel();
    await host.stopPlayback();
    await host.dispose();
    stdout.write('\x1b[?25h\x1b[?1049l\nBye bye!\n');
    exit(0);
  }
}

String? _soxInputType() {
  if (Platform.isMacOS) return 'coreaudio';
  if (Platform.isLinux) return 'alsa';
  if (Platform.isWindows) return 'waveaudio';
  return null;
}

Future<void> _listDevices(String inputMode) async {
  if (inputMode == 'ffmpeg') {
    await _listFfmpegDevices();
    return;
  }
  await _listSoxDevices();
}

Future<void> _listSoxDevices() async {
  if (Platform.isMacOS) {
    final devices = await _listMacOSCoreAudioInputs();
    if (devices.isNotEmpty) {
      stdout.writeln('Audio input devices (CoreAudio / SoX):');
      for (final d in devices) {
        final rate = d.sampleRate != null ? ', ${d.sampleRate} Hz' : '';
        final defaultTag = d.isDefault ? ' [default]' : '';
        stdout.writeln(
          '  "${d.name}" (${d.inputChannels} ch$rate)$defaultTag',
        );
      }
      stdout.writeln('');
      stdout.writeln(
        'Use with: dart run example/interactive/tuner.dart --device "<name>"',
      );
      return;
    }

    // Fallback: ask SoX directly to enumerate CoreAudio devices.
    if (await hasExecutable('sox')) {
      final res = await Process.run('sox', [
        '-V6',
        '-t',
        'coreaudio',
        '__list_devices__',
        '-n',
      ]);
      final stderrText = res.stderr.toString();
      final matches = RegExp(
        r'Found Audio Device "([^"]+)"',
      ).allMatches(stderrText);
      final names = {for (final m in matches) m.group(1)!};
      if (names.isNotEmpty) {
        stdout.writeln('Audio devices (SoX CoreAudio):');
        for (final name in names) {
          stdout.writeln('  "$name"');
        }
        stdout.writeln('');
        stdout.writeln(
          'Use with: dart run example/interactive/tuner.dart --device "<name>"',
        );
        return;
      }
    }

    stdout.writeln('No audio input devices found.');
    return;
  }

  if (Platform.isLinux) {
    if (await hasExecutable('arecord')) {
      final res = await Process.run('arecord', ['-l']);
      stdout.write(res.stdout);
      stdout.writeln(
        '\nUse with: dart run example/interactive/tuner.dart --device "hw:<card>,<device>"',
      );
      return;
    }
    if (await hasExecutable('pactl')) {
      final res = await Process.run('pactl', ['list', 'short', 'sources']);
      stdout.write(res.stdout);
      return;
    }
  }

  stderr.writeln(
    'Device listing for SoX is not supported on ${Platform.operatingSystem}.',
  );
}

Future<
  List<({String name, int inputChannels, int? sampleRate, bool isDefault})>
>
_listMacOSCoreAudioInputs() async {
  try {
    final res = await Process.run('system_profiler', [
      'SPAudioDataType',
      '-json',
    ]);
    if (res.exitCode != 0) return const [];

    final decoded = jsonDecode(res.stdout.toString());
    if (decoded is! Map<String, Object?>) return const [];
    final sections = decoded['SPAudioDataType'];
    if (sections is! List) return const [];

    final result =
        <({String name, int inputChannels, int? sampleRate, bool isDefault})>[];

    for (final section in sections) {
      if (section is! Map) continue;
      final items = section['_items'];
      if (items is! List) continue;
      for (final item in items) {
        if (item is! Map) continue;
        final inputs = item['coreaudio_device_input'];
        final inputChannels = inputs is num ? inputs.toInt() : 0;
        if (inputChannels <= 0) continue;

        final name = item['_name']?.toString();
        if (name == null || name.isEmpty) continue;

        final srate = item['coreaudio_device_srate'];
        final sampleRate = srate is num ? srate.toInt() : null;
        final isDefault =
            item['coreaudio_default_audio_input_device'] == 'spaudio_yes';

        result.add((
          name: name,
          inputChannels: inputChannels,
          sampleRate: sampleRate,
          isDefault: isDefault,
        ));
      }
    }
    return result;
  } catch (_) {
    return const [];
  }
}

Future<void> _listFfmpegDevices() async {
  if (!await hasExecutable('ffmpeg')) {
    stderr.writeln('ffmpeg not found on PATH.');
    exit(1);
  }
  if (Platform.isMacOS) {
    final res = await Process.run('ffmpeg', [
      '-f',
      'avfoundation',
      '-list_devices',
      'true',
      '-i',
      '',
    ]);
    stdout.write(res.stderr);
    return;
  }
  stderr.writeln(
    'Device listing for ffmpeg is not supported on ${Platform.operatingSystem}.',
  );
}

/// Holds and smooths raw [PitchReading]s for steady tuner display:
/// - 3-sample median filter on frequency to reject single-hop octave glitches
/// - EMA smoothing on frequency/cents (snapping immediately on note change)
/// - Short hold window across brief unpitched dropouts before clearing
class _PitchSmoother({
  final Duration holdDuration = const Duration(milliseconds: 400),
  final double alpha = 0.25,
}) {
  final List<double> _recentHz = [];
  DateTime? _lastPitchAt;
  double? _smoothedHz;
  double? _smoothedCents;
  double _clarity = 0.0;
  Note? _note;
  bool _live = false;

  void add(PitchReading reading, [DateTime? now]) {
    final timestamp = now ?? DateTime.now();
    if (!reading.hasPitch) {
      _live = false;
      _clarity = reading.clarity;
      return;
    }

    _lastPitchAt = timestamp;
    _live = true;
    _clarity = reading.clarity;

    _recentHz.add(reading.frequency);
    if (_recentHz.length > 3) _recentHz.removeAt(0);
    final medianHz = _median(_recentHz);

    final midi = hzToMidi(medianHz, reading.a4);
    final rounded = midi.round();
    final cents = (midi - rounded) * 100.0;

    if (_note?.midi != rounded || _smoothedHz == null) {
      // Snap immediately when switching notes.
      _note = Note(rounded, reading.a4);
      _smoothedHz = medianHz;
      _smoothedCents = cents;
    } else {
      _smoothedHz = _smoothedHz! * (1.0 - alpha) + medianHz * alpha;
      _smoothedCents = _smoothedCents! * (1.0 - alpha) + cents * alpha;
    }
  }

  /// Returns the current smoothed display snapshot, or `null` once the hold
  /// window expires.
  ({
    double frequency,
    Note note,
    double cents,
    double clarity,
    bool isLive,
  })?
  current([DateTime? now]) {
    final lastAt = _lastPitchAt;
    if (lastAt == null || _note == null || _smoothedHz == null) return null;

    final timestamp = now ?? DateTime.now();
    if (timestamp.difference(lastAt) > holdDuration) {
      _reset();
      return null;
    }

    return (
      frequency: _smoothedHz!,
      note: _note!,
      cents: _smoothedCents!,
      clarity: _clarity,
      isLive: _live,
    );
  }

  void _reset() {
    _recentHz.clear();
    _lastPitchAt = null;
    _smoothedHz = null;
    _smoothedCents = null;
    _note = null;
    _live = false;
  }

  static double _median(List<double> values) {
    if (values.length == 1) return values[0];
    if (values.length == 2) return (values[0] + values[1]) * 0.5;

    final a = values[0], b = values[1], c = values[2];

    if ((a >= b && a <= c) || (a <= b && a >= c)) return a;
    if ((b >= a && b <= c) || (b <= a && b >= c)) return b;

    return c;
  }
}
