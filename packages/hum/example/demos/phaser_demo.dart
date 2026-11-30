import 'dart:math';

import 'package:hum/hum.dart';

import '../harness.dart';

/// Demonstrates the [Phaser] multi-stage allpass modulation effect.
///
/// A lush 3-voice vintage string-synth chord progression (Am -> F -> Dm -> Em)
/// is swept through a 6-stage [Phaser.toStereo] with quadrature LFO offset
/// and resonant feedback for classic 70s space-synth movement.
void main(List<String> args) => runDemo(
  name: 'phaser_demo',
  tempo: const Tempo(100),
  bars: 4,
  description:
      'Vintage 70s string-synth chords swept through a 6-stage stereo Phaser',
  args: args,
  builder: (context, tempo, _) {
    final chordClock = Clock(frequency: .value(1 / tempo.whole));

    final chords = [
      Note.parse('A2').minorChord,
      Note.parse('F2').majorChord,
      Note.parse('D2').minorChord,
      Note.parse('E2').minorChord,
    ];

    final numNotes = chords.map((c) => c.notes.length).reduce(max);

    final voices = [
      for (int v = 0; v < numNotes; v++)
        SawtoothOscillator(
          frequency: .signal(
            StepSequencer(
              clock: chordClock.trigger,
              steps: .value([for (final chord in chords) chord.hz[v]]),
            ).outlet,
          ),
        ).outlet,
    ];

    final chordMix = Sum(inputs: voices);

    final filter = SvfFilter(
      input: chordMix.outlet,
      cutoff: const .value(2600.0),
      resonance: const .value(0.9),
    );

    // 6-stage allpass Phaser (mono -> quadrature stereo)
    final phaser = Phaser.toStereo(
      input: filter.lowpass,
      stages: 6,
      rate: const .value(0.35),
      depth: const .value(0.95),
      minFreq: const .value(200.0),
      maxFreq: const .value(3200.0),
      feedback: const .value(0.65),
      mix: const .value(0.5),
    );

    return Mult(channels: phaser.outlets, value: const .value(0.2));
  },
);
