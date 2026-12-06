#include "pluginterfaces/vst/ivstaudioprocessor.h"
#include "pluginterfaces/vst/ivstcomponent.h"
#include "public.sdk/source/vst/hosting/hostclasses.h"
#include "public.sdk/source/vst/hosting/module.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <future>
#include <iostream>
#include <limits>
#include <stdexcept>
#include <string>
#include <string_view>

namespace {

using namespace Steinberg;
using namespace Steinberg::Vst;

constexpr int32 channels = 2;
constexpr int32 maxFrames = 512;
constexpr Sample32 gain = 0.5f;
constexpr Sample32 tolerance = 1e-7f;

void require(bool condition, std::string_view operation) {
    if (!condition) {
        throw std::runtime_error(std::string(operation));
    }
}

Sample32 verifyBlock(IAudioProcessor& processor, int32 frames, bool inPlace, uint64 silence) {
    std::array<std::array<Sample32, maxFrames>, channels> input;
    std::array<std::array<Sample32, maxFrames>, channels> output;
    for (int32 channel = 0; channel < channels; ++channel) {
        for (int32 frame = 0; frame < maxFrames; ++frame) {
            const auto value = ((frame * 5 + frames + channel * 23) % 61 - 30) / 32.0f;
            input[channel][frame] = (silence & (uint64{1} << channel)) ? 0.0f : value;
        }
        output[channel].fill(std::numeric_limits<Sample32>::quiet_NaN());
    }
    const auto original = input;
    Sample32* inputBuffers[] = {input[0].data(), input[1].data()};
    Sample32* outputBuffers[] = {output[0].data(), output[1].data()};

    AudioBusBuffers inputBus;
    inputBus.numChannels = channels;
    inputBus.silenceFlags = silence;
    inputBus.channelBuffers32 = inputBuffers;
    AudioBusBuffers outputBus;
    outputBus.numChannels = channels;
    outputBus.channelBuffers32 = inPlace ? inputBuffers : outputBuffers;

    ProcessData data;
    data.processMode = kRealtime;
    data.symbolicSampleSize = kSample32;
    data.numSamples = frames;
    data.numInputs = 1;
    data.numOutputs = 1;
    data.inputs = &inputBus;
    data.outputs = &outputBus;
    require(processor.process(data) == kResultOk, "process failed");

    Sample32 maxError = 0;
    uint64 expectedSilence = 0;
    const auto& rendered = inPlace ? input : output;
    for (int32 channel = 0; channel < channels; ++channel) {
        const auto& expectedPlane = original[channel];
        if (std::all_of(expectedPlane.begin(), expectedPlane.begin() + frames,
                        [](Sample32 sample) { return sample == 0.0f; })) {
            expectedSilence |= uint64{1} << channel;
        }
        for (int32 frame = 0; frame < frames; ++frame) {
            const auto expected = gain * expectedPlane[frame];
            const auto actual = rendered[channel][frame];
            const auto error = std::abs(actual - expected);
            if (!(error <= tolerance)) {
                std::cerr << "Block " << frames << ", channel " << channel << ", frame " << frame
                          << " (in-place=" << inPlace << ", silence=" << silence
                          << "): expected " << expected << ", got " << actual << '\n';
                throw std::runtime_error("gain verification failed");
            }
            maxError = std::max(maxError, error);
        }

        if (!inPlace) {
            require(input[channel] == original[channel], "out-of-place processing changed input");
        }
        for (int32 frame = frames; frame < maxFrames; ++frame) {
            const auto untouched = inPlace ? rendered[channel][frame] == original[channel][frame]
                                           : std::isnan(rendered[channel][frame]);
            require(untouched, "processing wrote past numSamples");
        }
    }
    require(outputBus.silenceFlags == expectedSilence, "incorrect output silence flags");
    return maxError;
}

void verifyRate(IComponent& component, IAudioProcessor& processor, double sampleRate) {
    ProcessSetup setup{kRealtime, kSample32, maxFrames, sampleRate};
    require(processor.setupProcessing(setup) == kResultOk, "setupProcessing failed");
    require(component.setActive(true) == kResultOk, "activation failed");
    require(processor.setProcessing(true) == kResultOk, "start processing failed");

    Sample32 maxError;
    try {
        // Exercise process on a different thread from component setup, as a host does.
        maxError = std::async(std::launch::async, [&processor] {
            constexpr int32 blockSizes[] = {1, 17, 63, 64, 127, 128, 255, 256, 511, maxFrames};
            Sample32 error = 0;
            for (const auto frames : blockSizes) {
                error = std::max(error, verifyBlock(processor, frames, false, 0));
                error = std::max(error, verifyBlock(processor, frames, true, 0));
                error = std::max(error, verifyBlock(processor, frames, false, 1));
                error = std::max(error, verifyBlock(processor, frames, false, 3));
            }
            return error;
        }).get();
    } catch (...) {
        processor.setProcessing(false);
        component.setActive(false);
        throw;
    }
    require(processor.setProcessing(false) == kResultOk, "stop processing failed");
    require(component.setActive(false) == kResultOk, "deactivation failed");
    std::cout << sampleRate << " Hz: 40 stereo blocks matched gain " << gain
              << " (1-512 frames, max absolute error " << maxError << ")\n";
}

}  // namespace

int main(int argc, const char* argv[]) {
    if (argc != 2) {
        std::cerr << "Usage: " << argv[0] << " /path/to/HumGain.vst3\n";
        return 2;
    }

    try {
        HostApplication host;
        std::string error;
        const auto module = VST3::Hosting::Module::create(argv[1], error);
        require(module != nullptr, "Could not load VST3 bundle: " + error);
        const auto& factory = module->getFactory();
        factory.setHostContext(&host);
        const auto classes = factory.classInfos();
        const auto effect = std::find_if(classes.begin(), classes.end(), [](const auto& info) {
            return info.category() == kVstAudioEffectClass;
        });
        require(effect != classes.end(), "No audio effect class found");
        auto component = factory.createInstance<IComponent>(effect->ID());
        require(static_cast<bool>(component), "Could not create IComponent");
        require(component->initialize(&host) == kResultOk, "Component initialization failed");
        FUnknownPtr<IAudioProcessor> processor(component.get());
        require(static_cast<bool>(processor), "IAudioProcessor is missing");
        require(processor->canProcessSampleSize(kSample32) == kResultOk, "Float32 is unsupported");

        require(component->getBusCount(kAudio, kInput) == 1 &&
                    component->getBusCount(kAudio, kOutput) == 1,
                "Expected one audio input and one audio output bus");
        auto inputArrangement = SpeakerArr::kStereo;
        auto outputArrangement = SpeakerArr::kStereo;
        require(processor->setBusArrangements(&inputArrangement, 1, &outputArrangement, 1) ==
                    kResultOk,
                "Stereo bus negotiation failed");
        require(component->activateBus(kAudio, kInput, 0, true) == kResultOk,
                "Input bus activation failed");
        require(component->activateBus(kAudio, kOutput, 0, true) == kResultOk,
                "Output bus activation failed");

        verifyRate(*component, *processor, 44100.0);
        verifyRate(*component, *processor, 48000.0);
        require(component->terminate() == kResultOk, "Component termination failed");
    } catch (const std::exception& error) {
        std::cerr << error.what() << '\n';
        return 1;
    }
    return 0;
}
