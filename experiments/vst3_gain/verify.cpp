#include "pluginterfaces/vst/ivstaudioprocessor.h"
#include "pluginterfaces/vst/ivstcomponent.h"
#include "public.sdk/source/vst/hosting/hostclasses.h"
#include "public.sdk/source/vst/hosting/module.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <fstream>
#include <future>
#include <iostream>
#include <limits>
#include <stdexcept>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

namespace {

using namespace Steinberg;
using namespace Steinberg::Vst;

constexpr size_t kChannels = 2;
constexpr size_t kMaxFrames = 512;
constexpr size_t kLatency = 64;
constexpr Sample32 kGain = 0.5f;
constexpr Sample32 kTolerance = 1e-7f;
constexpr size_t kBlockSizes[] = {1, 17, 63, 64, 127, 128, 255, 256, 511, kMaxFrames};
using StereoBlock = std::array<std::array<Sample32, kMaxFrames>, kChannels>;

void require(bool condition, std::string_view operation) {
    if (!condition) {
        throw std::runtime_error(std::string(operation));
    }
}

struct ComponentGuard {
    IComponent* component = nullptr;
    ~ComponentGuard() {
        if (component) {
            component->terminate();
        }
    }
};

Sample32 verifyBlock(IAudioProcessor& processor, size_t frames, bool inPlace, uint64 silence,
                     bool strict, StereoBlock& input, const StereoBlock& expected) {
    StereoBlock output;
    for (auto& plane : output) plane.fill(std::numeric_limits<Sample32>::quiet_NaN());
    const auto original = input;
    Sample32* inputBuffers[] = {input[0].data(), input[1].data()};
    Sample32* outputBuffers[] = {output[0].data(), output[1].data()};

    AudioBusBuffers inputBus;
    inputBus.numChannels = static_cast<int32>(kChannels);
    inputBus.silenceFlags = silence;
    inputBus.channelBuffers32 = inputBuffers;
    AudioBusBuffers outputBus;
    outputBus.numChannels = static_cast<int32>(kChannels);
    // Pre-poison output silenceFlags to ensure the plugin resets stale flags.
    outputBus.silenceFlags = strict ? ~uint64{0} : 0;
    outputBus.channelBuffers32 = inPlace ? inputBuffers : outputBuffers;

    ProcessData data;
    data.processMode = kRealtime;
    data.symbolicSampleSize = kSample32;
    data.numSamples = static_cast<int32>(frames);
    data.numInputs = 1;
    data.numOutputs = 1;
    data.inputs = &inputBus;
    data.outputs = &outputBus;
    require(processor.process(data) == kResultOk, "process failed");

    Sample32 maxError = 0;
    uint64 expectedSilence = 0;
    const auto& rendered = inPlace ? input : output;
    for (size_t channel = 0; channel < kChannels; ++channel) {
        bool allZero = true;
        for (size_t frame = 0; frame < frames; ++frame) {
            const auto reference = expected[channel][frame];
            if (reference != 0.0f) {
                allZero = false;
            }
            const auto actual = rendered[channel][frame];
            const auto error = std::abs(actual - reference);
            if (!(error <= kTolerance)) {
                std::cerr << "Block " << frames << ", channel " << channel << ", frame " << frame
                          << " (in-place=" << inPlace << ", silence=" << silence
                          << "): expected " << reference << ", got " << actual << '\n';
                throw std::runtime_error("sample verification failed");
            }
            maxError = std::max(maxError, error);
        }
        if (allZero) {
            expectedSilence |= uint64{1} << channel;
        }

        if (!inPlace) {
            require(input[channel] == original[channel], "out-of-place processing changed input");
        }
        for (size_t frame = frames; frame < kMaxFrames; ++frame) {
            const auto untouched = inPlace ? rendered[channel][frame] == original[channel][frame]
                                           : std::isnan(rendered[channel][frame]);
            require(untouched, "processing wrote past numSamples");
        }
    }
    if (strict) {
        require(outputBus.silenceFlags == expectedSilence, "incorrect output silence flags");
    } else {
        // VST3 makes silence reporting optional, but any reported flag must be true.
        require((outputBus.silenceFlags & ~expectedSilence) == 0, "incorrect output silence flags");
    }
    return maxError;
}

void verifyEdgeCases(IAudioProcessor& processor, bool strict) {
    // Zero-frame parameter flush with no audio buses.
    ProcessData flushData;
    flushData.processMode = kRealtime;
    flushData.symbolicSampleSize = kSample32;
    flushData.numSamples = 0;
    flushData.numInputs = 0;
    flushData.numOutputs = 0;
    require(processor.process(flushData) == kResultOk, "zero-frame flush failed");

    if (!strict) return;

    // Active output bus with no input bus must emit clean silence.
    std::array<std::array<Sample32, 64>, kChannels> output;
    for (auto& plane : output) {
        plane.fill(1.0f);
    }
    Sample32* outputBuffers[] = {output[0].data(), output[1].data()};
    AudioBusBuffers outputBus;
    outputBus.numChannels = static_cast<int32>(kChannels);
    outputBus.silenceFlags = 0;
    outputBus.channelBuffers32 = outputBuffers;

    ProcessData noInputData;
    noInputData.processMode = kRealtime;
    noInputData.symbolicSampleSize = kSample32;
    noInputData.numSamples = 64;
    noInputData.numInputs = 0;
    noInputData.numOutputs = 1;
    noInputData.outputs = &outputBus;
    require(processor.process(noInputData) == kResultOk, "no-input silence fill failed");
    require(outputBus.silenceFlags == 3, "no-input output silenceFlags should be 3");
    for (const auto& plane : output) {
        require(std::all_of(plane.begin(), plane.end(), [](Sample32 s) { return s == 0.0f; }),
                "no-input output buffer was not zeroed");
    }
}

template <typename Verify>
void whileActive(IComponent& component, IAudioProcessor& processor, double sampleRate,
                 size_t latency, Verify verify) {
    ProcessSetup setup{kRealtime, kSample32, static_cast<int32>(kMaxFrames), sampleRate};
    require(processor.setupProcessing(setup) == kResultOk, "setupProcessing failed");
    require(component.setActive(true) == kResultOk, "activation failed");
    try {
        require(processor.getLatencySamples() == latency, "incorrect reported latency");
        verify();
    } catch (...) {
        component.setActive(false);
        throw;
    }
    require(component.setActive(false) == kResultOk, "deactivation failed");
}

template <typename Verify>
auto runAudioPass(IAudioProcessor& processor, Verify verify) {
    require(processor.setProcessing(true) == kResultOk, "start processing failed");
    decltype(verify()) result;
    try {
        // Exercise process on a different thread from component setup, as a host does.
        result = std::async(std::launch::async, verify).get();
    } catch (...) {
        processor.setProcessing(false);
        throw;
    }
    require(processor.setProcessing(false) == kResultOk, "stop processing failed");
    return result;
}

void verifyRate(IComponent& component, IAudioProcessor& processor, double sampleRate, bool strict) {
    const auto latency = strict ? 0 : kLatency;
    whileActive(component, processor, sampleRate, latency, [&] {
        const auto [maxError, blocksVerified] = runAudioPass(processor, [&] {
            Sample32 error = 0;
            size_t count = 0;
            size_t cursor = 0;
            std::array<std::array<Sample32, kLatency>, kChannels> delayed{};
            verifyEdgeCases(processor, strict);
            for (const auto frames : kBlockSizes) {
                for (const bool inPlace : {false, true}) {
                    for (const uint64 silence : {0, 1, 2, 3}) {
                        StereoBlock input;
                        StereoBlock expected;
                        for (size_t channel = 0; channel < kChannels; ++channel) {
                            const bool silent = (silence & (uint64{1} << channel)) != 0;
                            for (size_t frame = 0; frame < kMaxFrames; ++frame) {
                                const auto raw = static_cast<int32>((frame * 5 + frames + channel * 23) % 61) - 30;
                                const auto sample = static_cast<Sample32>(raw) / 32.0f;
                                // Only the strict C++ check puts nonzero data behind a silent flag.
                                input[channel][frame] = !strict && silent ? 0.0f : sample;
                                if (frame >= frames) continue;
                                const auto result = silent ? 0.0f : kGain * sample;
                                if (strict) {
                                    expected[channel][frame] = result;
                                } else {
                                    auto& pending = delayed[channel][(cursor + frame) % kLatency];
                                    expected[channel][frame] = pending;
                                    pending = result;
                                }
                            }
                        }
                        error = std::max(error, verifyBlock(processor, frames, inPlace, silence,
                                                           strict, input, expected));
                        cursor += frames;
                        ++count;
                    }
                }
            }
            return std::pair{error, count};
        });
        std::cout << sampleRate << " Hz: " << blocksVerified << " stereo blocks matched gain " << kGain
                  << " (1-" << kMaxFrames << " frames, latency " << latency << " samples, max absolute error "
                  << maxError << ")\n";
    });
}

struct Fixture {
    std::uint32_t sampleRate;
    std::uint32_t frames;
    std::array<std::vector<Sample32>, 2 * kChannels> planes;
};

Fixture loadFixture(const char* path) {
    std::ifstream file(path, std::ios::binary | std::ios::ate);
    require(file.is_open(), "could not open fixture");
    const auto fileSize = file.tellg();
    file.seekg(0);
    std::array<std::uint32_t, 2> header;
    require(static_cast<bool>(file.read(reinterpret_cast<char*>(header.data()), sizeof(header))),
            "could not read fixture header");
    Fixture fixture{header[0], header[1], {}};
    require(fixture.sampleRate > 0 && fixture.frames > 0 && fixture.frames % kLatency == 0,
            "fixture must contain complete Hum vectors");
    const auto planeSize = static_cast<std::streamsize>(static_cast<size_t>(fixture.frames) * sizeof(Sample32));
    const auto payloadSize = static_cast<std::streamoff>(fixture.planes.size()) * planeSize;
    require(fileSize == static_cast<std::streamoff>(sizeof(header)) + payloadSize,
            "incorrect fixture size");
    for (auto& plane : fixture.planes) {
        plane.resize(fixture.frames);
        require(static_cast<bool>(file.read(reinterpret_cast<char*>(plane.data()), planeSize)),
                "could not read fixture samples");
    }
    return fixture;
}

void verifyFixture(IComponent& component, IAudioProcessor& processor, const Fixture& fixture) {
    // Stop and restart processing between schedules on the same active component.
    whileActive(component, processor, fixture.sampleRate, kLatency, [&] {
        for (const bool variable : {false, true}) {
            const auto [maxError, blocksVerified] = runAudioPass(processor, [&] {
                Sample32 error = 0;
                size_t count = 0;
                const auto total = static_cast<size_t>(fixture.frames) + kLatency;
                for (size_t offset = 0; offset < total; ++count) {
                    const auto blockSize = variable ? kBlockSizes[count % std::size(kBlockSizes)] : kLatency;
                    const auto frames = std::min(blockSize, total - offset);
                    StereoBlock input{};
                    StereoBlock expected;
                    for (size_t channel = 0; channel < kChannels; ++channel) {
                        // The final vector of zero input drains the delayed fixture output.
                        for (size_t frame = 0; frame < frames; ++frame) {
                            const auto index = offset + frame;
                            if (index < fixture.frames) input[channel][frame] = fixture.planes[channel][index];
                            expected[channel][frame] = index < kLatency
                                ? 0.0f : fixture.planes[kChannels + channel][index - kLatency];
                        }
                    }
                    error = std::max(error, verifyBlock(processor, frames, count % 2 != 0, 0,
                                                       false, input, expected));
                    offset += frames;
                }
                return std::pair{error, count};
            });
            std::cout << fixture.sampleRate << " Hz: " << fixture.frames << " fixture frames matched after "
                      << kLatency << " samples of latency (" << blocksVerified
                      << (variable ? " variable" : " aligned") << " blocks, max absolute error "
                      << maxError << ")\n";
        }
    });
}

}  // namespace

int main(int argc, const char* argv[]) {
    const auto mode = argc >= 3 ? std::string_view(argv[2]) : "--strict";
    const bool fixtureMode = argc == 4 && mode == "--fixture";
    const bool gainMode = argc >= 2 && argc <= 3 && (mode == "--strict" || mode == "--portable");
    if (!fixtureMode && !gainMode) {
        std::cerr << "Usage: " << argv[0] << " /path/to/HumGain.vst3 [--strict|--portable|--fixture PATH]\n";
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
        ComponentGuard guard{component.get()};

        FUnknownPtr<IAudioProcessor> processor(component.get());
        require(static_cast<bool>(processor), "IAudioProcessor is missing");
        require(processor->canProcessSampleSize(kSample32) == kResultTrue, "Float32 is unsupported");
        require(processor->canProcessSampleSize(kSample64) != kResultTrue, "Float64 should be unsupported");

        require(component->getBusCount(kAudio, kInput) == 1 &&
                    component->getBusCount(kAudio, kOutput) == 1,
                "Expected one audio input and one audio output bus");
        auto monoArrangement = SpeakerArr::kMono;
        require(processor->setBusArrangements(&monoArrangement, 1, &monoArrangement, 1) == kResultFalse,
                "Mono bus arrangement should be rejected");
        auto inputArrangement = SpeakerArr::kStereo;
        auto outputArrangement = SpeakerArr::kStereo;
        require(processor->setBusArrangements(&inputArrangement, 1, &outputArrangement, 1) ==
                    kResultOk,
                "Stereo bus negotiation failed");
        require(component->activateBus(kAudio, kInput, 0, true) == kResultOk,
                "Input bus activation failed");
        require(component->activateBus(kAudio, kOutput, 0, true) == kResultOk,
                "Output bus activation failed");

        if (fixtureMode) {
            verifyFixture(*component, *processor, loadFixture(argv[3]));
        } else {
            verifyRate(*component, *processor, 44100.0, mode == "--strict");
            verifyRate(*component, *processor, 48000.0, mode == "--strict");
        }
        guard.component = nullptr;
        require(component->terminate() == kResultOk, "Component termination failed");
    } catch (const std::exception& error) {
        std::cerr << error.what() << '\n';
        return 1;
    }
    return 0;
}
