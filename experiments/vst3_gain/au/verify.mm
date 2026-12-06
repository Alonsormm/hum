#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>

#include <algorithm>
#include <array>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <fstream>
#include <iostream>
#include <limits>
#include <stdexcept>
#include <string_view>
#include <vector>

namespace {

constexpr size_t kLatency = 64;
constexpr size_t kMaxFrames = 512;
constexpr float kTolerance = 1e-7f;

void require(bool success, const char* message) {
    if (!success) throw std::runtime_error(message);
}

void checkStatus(OSStatus status, const char* operation) {
    if (status != noErr) {
        throw std::runtime_error(std::string(operation) + " (status " + std::to_string(status) + ")");
    }
}

OSType fourCC(std::string_view value) {
    require(value.size() == 4, "Audio Unit codes must have four characters");
    OSType result = 0;
    for (unsigned char byte : value) result = (result << 8) | byte;
    return result;
}

struct Audio {
    uint32_t sampleRate = 48000;
    uint32_t frames = 8192;
    std::array<std::vector<float>, 4> planes;
};

Audio gainSignal() {
    Audio audio;
    for (auto& plane : audio.planes) plane.resize(audio.frames);
    for (size_t ch = 0; ch < 2; ++ch) {
        for (size_t frame = 0; frame < audio.frames; ++frame) {
            const auto sample = static_cast<float>(static_cast<int>((frame * 5 + ch * 23) % 61) - 30) / 32.0f;
            audio.planes[ch][frame] = sample;
            audio.planes[ch + 2][frame] = 0.5f * sample;
        }
    }
    return audio;
}

Audio readFixture(const char* path) {
    Audio audio;
    std::ifstream file(path, std::ios::binary | std::ios::ate);
    require(file.is_open(), "could not open audio fixture");
    const auto bytes = file.tellg();
    file.seekg(0);
    std::array<uint32_t, 2> header;
    require(bool(file.read(reinterpret_cast<char*>(header.data()), sizeof(header))), "invalid fixture header");
    audio.sampleRate = header[0];
    audio.frames = header[1];
    const auto planeBytes = static_cast<std::streamsize>(audio.frames) * sizeof(float);
    require(audio.sampleRate > 0 && audio.frames > 0 && audio.frames % kLatency == 0 &&
            bytes == static_cast<std::streamoff>(sizeof(header) + 4 * planeBytes), "invalid fixture size");
    for (auto& plane : audio.planes) {
        plane.resize(audio.frames);
        require(bool(file.read(reinterpret_cast<char*>(plane.data()), planeBytes)), "truncated audio fixture");
    }
    return audio;
}

AUAudioUnit* instantiate(AudioComponentDescription desc, AudioComponentInstantiationOptions options) {
    require(AudioComponentFindNext(nullptr, &desc) != nullptr, "Audio Unit component was not registered");
    __block AUAudioUnit* unit = nil;
    __block NSError* failure = nil;
    __block bool ready = false;
    [AUAudioUnit instantiateWithComponentDescription:desc options:options
                                   completionHandler:^(AUAudioUnit* instance, NSError* error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            unit = instance;
            failure = error;
            ready = true;
        });
    }];
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(15);
    while (!ready && std::chrono::steady_clock::now() < deadline) {
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    }
    require(ready, "timed out instantiating Audio Unit");
    if (unit == nil && failure != nil) throw std::runtime_error(failure.localizedDescription.UTF8String);
    require(unit != nil, "Audio Unit returned no instance");
    return unit;
}

struct Input {
    std::array<std::array<float, kMaxFrames>, 2> planes{};
    Float64 cursor = 0;
    UInt32 available = 0;

    OSStatus pull(const AudioTimeStamp* time, UInt32 frames, UInt32 bus, AudioBufferList* data) const {
        const auto offset = time->mSampleTime - cursor;
        if (bus != 0 || data->mNumberBuffers != 2 || offset < 0 || offset + frames > available) {
            return kAudioUnitErr_InvalidPropertyValue;
        }
        const auto bytes = static_cast<UInt32>(frames * sizeof(float));
        for (size_t ch = 0; ch < 2; ++ch) {
            const auto* samples = planes[ch].data() + static_cast<size_t>(offset);
            auto& buffer = data->mBuffers[ch];
            if (buffer.mData != nullptr) {
                if (buffer.mDataByteSize < bytes) return kAudioUnitErr_InvalidPropertyValue;
                std::memcpy(buffer.mData, samples, bytes);
            } else {
                buffer.mData = const_cast<float*>(samples);
            }
            buffer.mDataByteSize = bytes;
            buffer.mNumberChannels = 1;
        }
        return noErr;
    }

    static OSStatus callback(void* context, AudioUnitRenderActionFlags*, const AudioTimeStamp* time,
                             UInt32 bus, UInt32 frames, AudioBufferList* data) {
        return static_cast<Input*>(context)->pull(time, frames, bus, data);
    }
};

template <typename Render>
void render(AVAudioFormat* format, const Audio& audio, bool variable, Input& input, Render renderBlock) {
    constexpr std::array<size_t, 11> sizes{1, 17, 63, 64, 127, 128, 255, 256, 511, 512, 11};
    auto* output = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:kMaxFrames];
    require(output != nil, "could not allocate output buffer");

    size_t blocks = 0;
    float maxError = 0;
    const size_t total = audio.frames + kLatency;
    for (size_t offset = 0; offset < total; ++blocks) {
        const auto frames = std::min(total - offset, variable ? sizes[blocks % sizes.size()] : kLatency);
        output.frameLength = static_cast<AVAudioFrameCount>(frames);
        for (size_t ch = 0; ch < 2; ++ch) {
            for (size_t f = 0; f < frames; ++f) {
                input.planes[ch][f] = offset + f < audio.frames ? audio.planes[ch][offset + f] : 0;
                output.floatChannelData[ch][f] = std::numeric_limits<float>::quiet_NaN();
            }
        }
        input.cursor = static_cast<Float64>(offset);
        input.available = static_cast<UInt32>(frames);
        AudioUnitRenderActionFlags flags = 0;
        AudioTimeStamp time{};
        time.mFlags = kAudioTimeStampSampleTimeValid;
        time.mSampleTime = input.cursor;
        checkStatus(renderBlock(&flags, &time, input.available, output.mutableAudioBufferList), "Audio Unit render");
        for (size_t ch = 0; ch < 2; ++ch) {
            for (size_t f = 0; f < frames; ++f) {
                const auto position = offset + f;
                const auto expected = position < kLatency ? 0 : audio.planes[ch + 2][position - kLatency];
                const auto actual = output.floatChannelData[ch][f];
                const auto error = std::abs(actual - expected);
                if (!(error <= kTolerance)) {
                    std::cerr << "Frame " << position << ", channel " << ch << ", expected "
                              << expected << ", got " << actual << '\n';
                    throw std::runtime_error("Audio Unit output did not match reference");
                }
                maxError = std::max(maxError, error);
            }
        }
        offset += frames;
    }
    std::cout << audio.sampleRate << " Hz: " << audio.frames << " stereo frames matched after "
              << kLatency << " samples of latency (" << blocks << (variable ? " variable" : " aligned")
              << " blocks, max absolute error " << maxError << ")\n";
}

void checkLatency(double seconds, uint32_t rate) {
    const auto frames = seconds * rate;
    if (!(std::abs(frames - kLatency) <= 1e-6)) {
        std::cerr << "Reported latency " << frames << " samples\n";
        throw std::runtime_error("Audio Unit latency is not 64 samples");
    }
}

void verifyV2(AudioComponentDescription desc, const Audio& audio) {
    const auto component = AudioComponentFindNext(nullptr, &desc);
    require(component != nullptr, "AUv2 component was not registered");
    Input input;
    struct Instance {
        AudioUnit unit = nullptr;
        ~Instance() { if (unit != nullptr) AudioComponentInstanceDispose(unit); }
    } instance;
    checkStatus(AudioComponentInstanceNew(component, &instance.unit), "instantiate AUv2");
    const auto unit = instance.unit;
    auto* format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:audio.sampleRate channels:2];
    const auto* stream = format.streamDescription;
    for (const auto scope : {kAudioUnitScope_Input, kAudioUnitScope_Output}) {
        checkStatus(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, scope, 0,
                                         stream, sizeof(*stream)), "set AUv2 stereo format");
    }
    const UInt32 maxFrames = kMaxFrames;
    checkStatus(AudioUnitSetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global,
                                     0, &maxFrames, sizeof(maxFrames)), "set AUv2 maximum frames");
    const AURenderCallbackStruct callback{Input::callback, &input};
    checkStatus(AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input,
                                     0, &callback, sizeof(callback)), "install AUv2 input callback");
    checkStatus(AudioUnitInitialize(unit), "initialize AUv2");
    Float64 seconds = 0;
    UInt32 size = sizeof(seconds);
    checkStatus(AudioUnitGetProperty(unit, kAudioUnitProperty_Latency, kAudioUnitScope_Global,
                                     0, &seconds, &size), "read AUv2 latency");
    checkLatency(seconds, audio.sampleRate);
    const auto renderBlock = [unit](auto* flags, const auto* time, UInt32 frames, AudioBufferList* out) {
        return AudioUnitRender(unit, flags, time, 0, frames, out);
    };
    render(format, audio, false, input, renderBlock);
    checkStatus(AudioUnitReset(unit, kAudioUnitScope_Global, 0), "reset AUv2");
    render(format, audio, true, input, renderBlock);
    checkStatus(AudioUnitUninitialize(unit), "uninitialize AUv2");
}

void verify(AUAudioUnit* unit, const Audio& audio) {
    auto* format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:audio.sampleRate channels:2];
    require(unit.inputBusses.count == 1 && unit.outputBusses.count == 1, "expected one stereo input and output bus");
    NSError* error = nil;
    if (![unit.inputBusses[0] setFormat:format error:&error] ||
        ![unit.outputBusses[0] setFormat:format error:&error]) {
        throw std::runtime_error(error ? error.localizedDescription.UTF8String : "Audio Unit rejected stereo format");
    }
    unit.maximumFramesToRender = kMaxFrames;
    if (![unit allocateRenderResourcesAndReturnError:&error]) {
        throw std::runtime_error(error ? error.localizedDescription.UTF8String : "could not allocate render resources");
    }
    checkLatency(unit.latency, audio.sampleRate);
    Input input;
    const auto* source = &input;
    AURenderPullInputBlock pull = ^OSStatus(AudioUnitRenderActionFlags*, const AudioTimeStamp* time,
                                          AUAudioFrameCount frames, NSInteger bus, AudioBufferList* data) {
        return source->pull(time, frames, static_cast<UInt32>(bus), data);
    };
    const auto renderAudio = unit.renderBlock;
    const auto renderBlock = [&](auto* flags, const auto* time, UInt32 frames, AudioBufferList* out) {
        return renderAudio(flags, time, frames, 0, out, pull);
    };
    render(format, audio, false, input, renderBlock);
    [unit reset];
    render(format, audio, true, input, renderBlock);
    [unit deallocateRenderResources];
}

} // namespace

int main(int argc, const char* argv[]) {
    @autoreleasepool {
        try {
            require(argc >= 3, "Usage: verify_au SUBTYPE MANUFACTURER [--in-process|--out-of-process] [--fixture PATH]");
            const AudioComponentDescription desc{kAudioUnitType_Effect, fourCC(argv[1]), fourCC(argv[2]), 0, 0};
            AudioComponentInstantiationOptions options = 0;
            const char* fixture = nullptr;
            for (int i = 3; i < argc; ++i) {
                const std::string_view flag(argv[i]);
                if (flag == "--in-process") options = kAudioComponentInstantiation_LoadInProcess;
                else if (flag == "--out-of-process") options = kAudioComponentInstantiation_LoadOutOfProcess;
                else if (flag == "--fixture" && i + 1 < argc) fixture = argv[++i];
                else throw std::runtime_error("unknown Audio Unit verifier option");
            }
            const auto audio = fixture ? readFixture(fixture) : gainSignal();
            if (options == kAudioComponentInstantiation_LoadInProcess) {
                verifyV2(desc, audio);
            } else {
                verify(instantiate(desc, options), audio);
            }
        } catch (const std::exception& error) {
            std::cerr << error.what() << '\n';
            return 1;
        }
    }
    return 0;
}
