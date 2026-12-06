#include "public.sdk/source/main/pluginfactory.h"
#include "public.sdk/source/vst/vstaudioeffect.h"
#include "public.sdk/source/vst/vsteditcontroller.h"

#include <algorithm>
#include <cerrno>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <filesystem>
#include <limits>
#include <string>
#include <thread>
#include <vector>

#include <crt_externs.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>

using namespace Steinberg;
using namespace Steinberg::Vst;
using namespace std::chrono_literals;

namespace {

const FUID processorId(0x2681317F, 0x248C4658, 0x9DD89903, 0x8C13B943);
const FUID controllerId(0x8EA88383, 0xFAA94647, 0xAD35C8F4, 0x48BCE0FD);
using Clock = std::chrono::steady_clock;

constexpr int32 kChannels = 2;
constexpr int32 kMaxSupportedBlockSize = 1 << 20;
constexpr double kMinSampleRate = 1.0;
constexpr double kMaxSampleRate = 1e7; // Covers Steinberg validator's 1.23 MHz test while preventing overflow.
constexpr int kWorkerIpcFd = 3;

bool isValidSetup(const ProcessSetup& setup) noexcept {
    return setup.maxSamplesPerBlock > 0 && setup.maxSamplesPerBlock <= kMaxSupportedBlockSize &&
           std::isfinite(setup.sampleRate) && setup.sampleRate >= kMinSampleRate &&
           setup.sampleRate <= kMaxSampleRate;
}

// Use one deadline across the complete request and reply. IPC can still block
// process() up to this budget, so this is a functional experiment only.
bool transfer(int fd, void* buffer, size_t length, bool writing, Clock::time_point deadline) noexcept {
    auto* bytes = static_cast<char*>(buffer);
    while (length != 0) {
        if (Clock::now() >= deadline) return false;
        const auto done = writing ? send(fd, bytes, length, 0) : recv(fd, bytes, length, 0);
        if (done > 0) {
            bytes += done;
            length -= static_cast<size_t>(done);
            continue;
        }
        if (done == 0) return false;
        if (errno == EINTR) continue;
        if (errno != EAGAIN && errno != EWOULDBLOCK) return false;

        const auto remaining = std::chrono::ceil<std::chrono::milliseconds>(deadline - Clock::now());
        if (remaining.count() <= 0) return false;
        const auto timeoutMs = std::min<int64_t>(remaining.count(), std::numeric_limits<int>::max());
        pollfd event{fd, static_cast<short>(writing ? POLLOUT : POLLIN), 0};
        if (poll(&event, 1, static_cast<int>(timeoutMs)) < 0 && errno != EINTR) return false;
    }
    return true;
}

class Worker {
public:
    Worker() = default;
    ~Worker() { stop(); }
    Worker(const Worker&) = delete;
    Worker& operator=(const Worker&) = delete;
    Worker(Worker&&) = delete;
    Worker& operator=(Worker&&) = delete;

    bool start(double sampleRate, int32 maxFrames) {
        stop();
        // dladdr locates this module even when a DAW moves or renames its bundle.
        Dl_info module{};
        if (!dladdr(&processorId, &module) || !module.dli_fname) return false;
        auto path = (std::filesystem::path(module.dli_fname).parent_path() / "hum_gain_worker").string();
        auto rate = std::to_string(std::lround(sampleRate));
        auto limit = std::to_string(maxFrames);
        auto ipcFd = std::to_string(kWorkerIpcFd);
        char* args[]{path.data(), rate.data(), limit.data(), ipcFd.data(), nullptr};

        int sockets[2];
        if (socketpair(AF_UNIX, SOCK_STREAM, 0, sockets) != 0) return false;
        const bool configured = configureSocket(sockets[0]) && configureSocket(sockets[1]) &&
                                setNonBlocking(sockets[0]);

        posix_spawn_file_actions_t actions;
        posix_spawnattr_t attr;
        bool actionsInit = false;
        bool attrInit = false;
        auto result = -1;
        if (configured && posix_spawn_file_actions_init(&actions) == 0) {
            actionsInit = true;
            if (posix_spawnattr_init(&attr) == 0) {
                attrInit = true;
                result = posix_spawnattr_setflags(&attr, POSIX_SPAWN_CLOEXEC_DEFAULT);
                if (result == 0) {
                    result = posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
                }
                if (result == 0) {
                    result = posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
                }
                if (result == 0) {
                    if (fcntl(STDERR_FILENO, F_GETFD) != -1) {
                        result = posix_spawn_file_actions_addinherit_np(&actions, STDERR_FILENO);
                    } else {
                        result = posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
                    }
                }
                if (result == 0) {
                    result = posix_spawn_file_actions_adddup2(&actions, sockets[1], kWorkerIpcFd);
                }
                if (result == 0) {
                    result = posix_spawn(&pid_, path.c_str(), &actions, &attr, args, *_NSGetEnviron());
                }
            }
        }
        if (attrInit) posix_spawnattr_destroy(&attr);
        if (actionsInit) posix_spawn_file_actions_destroy(&actions);
        close(sockets[1]);
        if (result != 0) {
            close(sockets[0]);
            pid_ = -1;
            return false;
        }
        fd_ = sockets[0];
        int32_t ready = 0;
        if (transfer(fd_, &ready, sizeof(ready), false, Clock::now() + 5s) && ready == 1) {
            return true;
        }
        stop();
        return false;
    }

    void stop() noexcept {
        if (fd_ != -1) {
            close(fd_);
            fd_ = -1;
        }
        if (pid_ != -1) {
            // Give the worker a short window to exit cleanly after EOF before escalating.
            auto waited = waitUntilExit(100ms);
            if (waited == 0) {
                kill(pid_, SIGTERM);
                waited = waitUntilExit(100ms);
            }
            if (waited == 0) {
                kill(pid_, SIGKILL);
                waitForExit(0);
            }
            pid_ = -1;
        }
    }

    bool exchange(int32_t frames, float* audio) noexcept {
        if (fd_ == -1) return false;
        const auto bytes = static_cast<size_t>(kChannels) * static_cast<size_t>(frames) * sizeof(float);
        const auto deadline = Clock::now() + 100ms;
        if (transfer(fd_, &frames, sizeof(frames), true, deadline) &&
            transfer(fd_, audio, bytes, true, deadline) &&
            transfer(fd_, audio, bytes, false, deadline)) {
            return true;
        }
        // A partial request/response breaks framing. Drop the connection until
        // the host deactivates and reactivates the instance.
        close(fd_);
        fd_ = -1;
        return false;
    }

private:
    static bool configureSocket(int& fd) noexcept {
        if (fd <= kWorkerIpcFd) {
            // Keep the socket out of the range targeted by dup2/open in the child.
            const auto moved = fcntl(fd, F_DUPFD_CLOEXEC, kWorkerIpcFd + 1);
            if (moved == -1) return false;
            close(fd);
            fd = moved;
        }
        constexpr int yes = 1;
        return fcntl(fd, F_SETFD, FD_CLOEXEC) != -1 &&
               setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes)) == 0;
    }

    static bool setNonBlocking(int fd) noexcept {
        const auto flags = fcntl(fd, F_GETFL, 0);
        return flags != -1 && fcntl(fd, F_SETFL, flags | O_NONBLOCK) != -1;
    }

    pid_t waitForExit(int options) const noexcept {
        pid_t result;
        do {
            result = waitpid(pid_, nullptr, options);
        } while (result == -1 && errno == EINTR);
        return result;
    }

    pid_t waitUntilExit(std::chrono::milliseconds budget) const noexcept {
        const auto deadline = Clock::now() + budget;
        auto waited = waitForExit(WNOHANG);
        while (waited == 0 && Clock::now() < deadline) {
            std::this_thread::sleep_for(1ms);
            waited = waitForExit(WNOHANG);
        }
        return waited;
    }

    int fd_ = -1;
    pid_t pid_ = -1;
};

FUnknown* createController(void*) { return static_cast<IEditController*>(new EditController); }

class Gain final : public AudioEffect {
public:
    Gain() { setControllerClass(controllerId); }

    static FUnknown* createInstance(void*) { return static_cast<IAudioProcessor*>(new Gain); }

    tresult PLUGIN_API initialize(FUnknown* context) override {
        const auto result = AudioEffect::initialize(context);
        if (result == kResultOk) {
            addAudioInput(STR16("Stereo In"), SpeakerArr::kStereo);
            addAudioOutput(STR16("Stereo Out"), SpeakerArr::kStereo);
        }
        return result;
    }

    tresult PLUGIN_API terminate() override {
        worker_.stop();
        return AudioEffect::terminate();
    }

    tresult PLUGIN_API setBusArrangements(SpeakerArrangement* inputs, int32 numInputs,
                                         SpeakerArrangement* outputs, int32 numOutputs) override {
        if (numInputs != 1 || numOutputs != 1 || !inputs || !outputs ||
            inputs[0] != SpeakerArr::kStereo || outputs[0] != SpeakerArr::kStereo) {
            return kResultFalse;
        }
        return AudioEffect::setBusArrangements(inputs, numInputs, outputs, numOutputs);
    }

    tresult PLUGIN_API setupProcessing(ProcessSetup& newSetup) override {
        if (!isValidSetup(newSetup)) return kResultFalse;
        return AudioEffect::setupProcessing(newSetup);
    }

    tresult PLUGIN_API setActive(TBool state) override {
        try {
            if (state) {
                if (!isValidSetup(processSetup) || processSetup.symbolicSampleSize != kSample32) {
                    return kResultFalse;
                }
                block_.resize(static_cast<size_t>(kChannels) *
                              static_cast<size_t>(processSetup.maxSamplesPerBlock));
                if (!worker_.start(processSetup.sampleRate, processSetup.maxSamplesPerBlock)) {
                    return kResultFalse;
                }
                const auto result = AudioEffect::setActive(state);
                if (result != kResultOk) {
                    worker_.stop();
                }
                return result;
            }
            worker_.stop();
            return AudioEffect::setActive(state);
        } catch (...) {
            worker_.stop();
            return kResultFalse;
        }
    }

    tresult PLUGIN_API setProcessing(TBool) override { return kResultOk; }
    tresult PLUGIN_API setState(IBStream*) override { return kResultOk; }
    tresult PLUGIN_API getState(IBStream*) override { return kResultOk; }

    tresult PLUGIN_API process(ProcessData& data) override {
        if (data.numSamples < 0 || data.numInputs < 0 || data.numOutputs < 0) return kInvalidArgument;
        // Hosts can flush parameters with zero frames or no output bus.
        if (data.numSamples == 0 || data.numOutputs == 0) return kResultOk;
        if (!data.outputs) return kResultFalse;

        const auto frames = data.numSamples;
        auto& output = data.outputs[0];
        if (data.symbolicSampleSize != kSample32 || frames > processSetup.maxSamplesPerBlock ||
            output.numChannels != kChannels || !output.channelBuffers32) {
            return kResultFalse;
        }
        for (int32 ch = 0; ch < kChannels; ++ch) {
            if (!output.channelBuffers32[ch]) return kResultFalse;
        }

        const auto frameCount = static_cast<size_t>(frames);
        // If no input bus is supplied while an output bus is active, emit clean silence.
        if (data.numInputs == 0) {
            output.silenceFlags = 0;
            for (int32 ch = 0; ch < kChannels; ++ch) {
                std::fill_n(output.channelBuffers32[ch], frameCount, 0.0f);
                output.silenceFlags |= uint64{1} << ch;
            }
            return kResultOk;
        }
        if (!data.inputs) return kResultFalse;

        auto& input = data.inputs[0];
        if (input.numChannels != kChannels ||
            block_.size() < static_cast<size_t>(kChannels) * frameCount) {
            return kResultFalse;
        }

        const auto bytes = frameCount * sizeof(float);
        for (int32 ch = 0; ch < kChannels; ++ch) {
            auto* plane = block_.data() + static_cast<size_t>(ch) * frameCount;
            if (input.silenceFlags & (uint64{1} << ch)) {
                std::fill_n(plane, frameCount, 0.0f);
            } else {
                if (!input.channelBuffers32 || !input.channelBuffers32[ch]) return kResultFalse;
                std::memcpy(plane, input.channelBuffers32[ch], bytes);
            }
        }

        output.silenceFlags = 0;
        const auto completed = worker_.exchange(frames, block_.data());
        for (int32 ch = 0; ch < kChannels; ++ch) {
            auto* dest = output.channelBuffers32[ch];
            if (completed) {
                const auto* plane = block_.data() + static_cast<size_t>(ch) * frameCount;
                std::memcpy(dest, plane, bytes);
                if (std::all_of(plane, plane + frameCount, [](float sample) { return sample == 0.0f; })) {
                    output.silenceFlags |= uint64{1} << ch;
                }
            } else {
                output.silenceFlags |= uint64{1} << ch;
                std::fill_n(dest, frameCount, 0.0f);
            }
        }
        return kResultOk;
    }

private:
    Worker worker_;
    std::vector<float> block_;
};

} // namespace

BEGIN_FACTORY_DEF("Hum experiment", "https://github.com/alexobviously/hum", "")
DEF_CLASS2(INLINE_UID_FROM_FUID(processorId), PClassInfo::kManyInstances, kVstAudioEffectClass,
           "Hum Gain Experiment", Vst::kDistributable, "Fx", "0.1.0", kVstVersionString, Gain::createInstance)
DEF_CLASS2(INLINE_UID_FROM_FUID(controllerId), PClassInfo::kManyInstances, kVstComponentControllerClass,
           "Hum Gain Experiment Controller", 0, "", "0.1.0", kVstVersionString, createController)
END_FACTORY
