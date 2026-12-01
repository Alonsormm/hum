import 'package:hum/hum.dart';

import '../harness.dart';

/// Demonstrates dual [EnvelopeFollower] modulation without external audio input:
///
/// 1. **Auto-Wah / Dynamic Filter (`mode: .peak`)**: Tracks accented and
///    ghost-note funk synth plucks to sweep a resonant [SvfFilter] open on
///    loud hits while keeping soft ghost notes dark and percussive.
/// 2. **Self-Ducking Delay & Reverb Bloom (`mode: .rms`)**: Tracks overall
///    phrase energy and ducks the stereo [Delay] + [Freeverb] return while notes
///    are playing, letting the wet echo/reverb bloom cleanly into rests.
void main(List<String> args) => runDemo(
  name: 'envelope_follower_demo',
  tempo: const Tempo(105),
  bars: 4,
  description: 'Auto-wah funk synth + RMS self-ducking delay/reverb bloom driven by EnvelopeFollower',
  args: args,
  builder: (context, tempo, _) {
    // 16th-note master clock (32 steps = 2 bars).
    final stepClock = Clock(
      frequency: .value(1 / tempo.sixteenth),
      pulseWidth: const .value(0.25),
    );

    // 2-bar E-minor pentatonic funk riff with a half-bar rest at the end of
    // bar 2 so the ducked delay & reverb bloom into the gap.
    final pitchSeq = StepSequencer.notes(
      clock: stepClock.trigger,
      notes: [
        // Bar 1: syncopated funk groove
        'E2', 'E2', 'G2', 'A2', 'B2', 'E2', 'D3', 'B2',
        'E2', 'E3', 'D3', 'B2', 'A2', 'G2', 'E2', 'E2',
        // Bar 2: accented turnaround -> 2 beats of space for wet bloom
        'E2', 'G2', 'B2', 'E3', 'G3', 'E3', 'D3', 'B2',
        'E2', 'E2', 'E2', 'E2', 'E2', 'E2', 'E2', 'E2',
      ],
    );

    // Per-step dynamics: 1.0 accents, 0.28 ghost notes, 0.0 rests.
    final accentSeq = StepSequencer.fromList(
      clock: stepClock.trigger,
      steps: const [
        // Bar 1
        1.0, 0.25, 0.8, 0.0, 0.95, 0.25, 1.0, 0.3,
        0.9, 0.3, 0.85, 0.0, 0.7, 0.25, 0.55, 0.0,
        // Bar 2 (stops cleanly on beat 3)
        1.0, 0.3, 0.9, 0.35, 1.0, 0.4, 0.85, 0.0,
        0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0,
      ],
    );

    // Funk clav / bass voice: sawtooth + octave-down square sub.
    final leadSaw = SawtoothOscillator(frequency: .signal(pitchSeq.outlet));
    final subFreq = Mult.mono(input: pitchSeq.outlet, value: const .value(0.5));
    final subSquare = SquareOscillator(frequency: .signal(subFreq.outlet));
    final rawTone = leadSaw.outlet + subSquare.outlet.mult(0.35).outlet;

    final pluckEnv = Decay.pure(
      trigger: stepClock.trigger,
      time: const .value(0.11),
      curve: .exponential,
    );
    final dynamicVoice = Mult.mono(
      input: rawTone,
      value: .signal((pluckEnv.outlet * accentSeq.outlet)),
    );

    // 1. Auto-Wah EnvelopeFollower (.peak): fast attack catches transients,
    // medium release glides down smoothly across each note.
    final wahFollower = dynamicVoice.outlet.envelopeFollower(
      attack: const .value(0.002),
      release: const .value(0.085),
      mode: .peak,
    );
    final wahCutoff = wahFollower.mapRange(260.0, 3600.0, inHigh: 0.75);
    final wahFilter = SvfFilter(
      input: dynamicVoice.outlet,
      cutoff: .signal(wahCutoff.outlet),
      resonance: const .value(3.4),
    );
    final funkyDry = Saturator.tube(
      wahFilter.lowpass,
      drive: const .value(1.5),
    );

    // 2. Self-Ducking EnvelopeFollower (.rms): tracks phrase loudness and ducks
    // the stereo delay + reverb wet return while notes are playing.
    final duckFollower = funkyDry.outlet.envelopeFollower(
      attack: const .value(0.008),
      release: const .value(0.240),
      mode: .rms,
    );
    final duckGain = duckFollower.mapRange(1.0, 0.08, inLow: 0.0, inHigh: 0.35);

    final delayL = Delay.mono(
      input: funkyDry.outlet,
      time: .value(tempo.dottedEighth),
      feedback: const .value(0.48),
      mix: const .value(1.0),
      damp: const .value(0.35),
    );
    final delayR = Delay.mono(
      input: funkyDry.outlet,
      time: .value(tempo.quarter),
      feedback: const .value(0.45),
      mix: const .value(1.0),
      damp: const .value(0.40),
    );
    final verb = Freeverb.stereo(
      left: delayL.outlet,
      right: delayR.outlet,
      roomSize: const .value(0.82),
      damp: const .value(0.45),
      mix: const .value(0.45),
    );

    final duckedWetL = Mult.mono(
      input: verb.left,
      value: .signal(duckGain.outlet),
    );
    final duckedWetR = Mult.mono(
      input: verb.right,
      value: .signal(duckGain.outlet),
    );

    // Light drum pocket underneath (kick on 1 & 3, subtle closed hat on 8ths).
    final beatClock = Clock(
      frequency: .value(1 / tempo.beat),
      pulseWidth: const .value(0.1),
    );
    final kickGateSeq = StepSequencer.fromList(
      clock: beatClock.trigger,
      steps: const [1.0, 0.0, 0.85, 0.0],
    );
    final kick = Kick(
      trigger: (beatClock.trigger * kickGateSeq.outlet),
      frequency: const .value(48.0),
      decay: const .value(0.18),
    );

    final eighthClock = Clock(
      frequency: .value(1 / tempo.eighth),
      pulseWidth: const .value(0.1),
    );
    final hat = HiHat.noise(
      trigger: eighthClock.trigger,
      decay: const .value(0.035),
      cutoff: const .value(8500.0),
    );

    final drums =
        (kick.outlet.mult(0.45).outlet + hat.outlet.mult(0.25).outlet);

    final mixL =
        (funkyDry.outlet.mult(0.55).outlet +
        duckedWetL.outlet.mult(0.50).outlet +
        drums);
    final mixR =
        (funkyDry.outlet.mult(0.55).outlet +
        duckedWetR.outlet.mult(0.50).outlet +
        drums);

    // Protect master output with brickwall Limiter.
    return Limiter.stereo(
      mixL,
      mixR,
      ceiling: const .value(-0.5),
      release: const .value(0.05),
    );
  },
);
