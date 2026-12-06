#![cfg(target_os = "macos")]

mod worker;

use nice_plug::prelude::*;
use std::sync::Arc;
use worker::Worker;

const MAX_FRAMES: u32 = 1 << 20;
// The streaming Dart worker buffers one Hum vector.
const STREAM_LATENCY_FRAMES: u32 = 64;

#[derive(Default, Params)]
struct GainParams {}

#[derive(Default)]
struct HumGain {
    params: Arc<GainParams>,
    worker: Option<Worker>,
    audio: Vec<f32>,
}

impl Plugin for HumGain {
    const NAME: &'static str = "Hum Gain Rust Experiment";
    const VENDOR: &'static str = "Hum experiment";
    const URL: &'static str = "https://github.com/alexobviously/hum";
    const EMAIL: &'static str = "";
    const VERSION: &'static str = env!("CARGO_PKG_VERSION");
    const AUDIO_IO_LAYOUTS: &'static [AudioIOLayout] = &[AudioIOLayout {
        main_input_channels: NonZeroU32::new(2),
        main_output_channels: NonZeroU32::new(2),
        ..AudioIOLayout::const_default()
    }];

    type Editor = ();
    type SysExMessage = ();
    type BackgroundTask = ();

    fn params(&self) -> Arc<dyn Params> {
        self.params.clone()
    }

    fn activate(
        &mut self,
        _layout: &AudioIOLayout,
        config: &BufferConfig,
        context: &mut impl ActivateContext<Self>,
    ) -> bool {
        self.deactivate();
        if !(1.0..=1e7).contains(&config.sample_rate)
            || !(1..=MAX_FRAMES).contains(&config.max_buffer_size)
        {
            return false;
        }
        let samples = 2 * config.max_buffer_size as usize;
        if self
            .audio
            .try_reserve(samples.saturating_sub(self.audio.len()))
            .is_err()
        {
            return false;
        }
        self.audio.resize(samples, 0.0);
        self.worker = Worker::start(config.sample_rate.round() as u32, config.max_buffer_size).ok();
        if self.worker.is_some() {
            context.set_latency_samples(STREAM_LATENCY_FRAMES);
        }
        self.worker.is_some()
    }

    fn process(
        &mut self,
        buffer: &mut Buffer,
        _aux: &mut AuxiliaryBuffers,
        _context: &mut impl ProcessContext<Self>,
    ) -> ProcessStatus {
        let frames = buffer.samples();
        if frames == 0 {
            return ProcessStatus::Normal;
        }
        let channels = buffer.as_slice();
        let transport = self.audio.get_mut(..frames.saturating_mul(2));
        if let ([left, right], Some(audio), Some(worker)) =
            (channels, transport, self.worker.as_mut())
        {
            let (input_left, input_right) = audio.split_at_mut(frames);
            input_left.copy_from_slice(left);
            input_right.copy_from_slice(right);
            if worker.exchange(frames as u32, audio) {
                let (output_left, output_right) = audio.split_at(frames);
                left.copy_from_slice(output_left);
                right.copy_from_slice(output_right);
                return ProcessStatus::Normal;
            }
        }
        for output in buffer.as_slice() {
            output.fill(0.0);
        }
        ProcessStatus::Normal
    }

    fn reset(&mut self) {
        if let Some(worker) = self.worker.as_mut() {
            worker.defer_reset();
        }
    }

    fn deactivate(&mut self) {
        self.worker = None;
    }
}

impl Vst3Plugin for HumGain {
    const VST3_CLASS_ID: [u8; 16] = *b"HumGainRustVST3!";
    const VST3_SUBCATEGORIES: &'static [Vst3SubCategory] = &[Vst3SubCategory::Fx];
}

nice_export_vst3!(HumGain);

impl ClapPlugin for HumGain {
    const CLAP_ID: &'static str = "org.hum-audio.experiments.gain";
    const CLAP_DESCRIPTION: Option<&'static str> = Some("Hum stereo gain");
    const CLAP_MANUAL_URL: Option<&'static str> = None;
    const CLAP_SUPPORT_URL: Option<&'static str> = None;
    const CLAP_FEATURES: &'static [ClapFeature] = &[ClapFeature::AudioEffect, ClapFeature::Stereo];
}

nice_export_clap!(HumGain);
