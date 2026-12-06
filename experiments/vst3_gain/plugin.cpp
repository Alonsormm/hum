#include "public.sdk/source/main/pluginfactory.h"
#include "public.sdk/source/vst/vstaudioeffect.h"
#include "public.sdk/source/vst/vsteditcontroller.h"

#include <algorithm>
#include <cerrno>
#include <chrono>
#include <cstdint>
#include <cstring>
#include <filesystem>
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

// Use one deadline across the complete request and reply. IPC can still block
// process() up to this budget, so this is a functional experiment only.
bool transfer(int fd, void* buffer, size_t length, bool writing, Clock::time_point deadline) {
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
        pollfd event{fd, static_cast<short>(writing ? POLLOUT : POLLIN), 0};
        if (poll(&event, 1, static_cast<int>(remaining.count())) < 0 && errno != EINTR) return false;
    }
    return true;
}

class Worker {
public:
    ~Worker() { stop(); }

    bool start(double sampleRate, int32 maxFrames) {
        stop();
        // dladdr locates this module even when a DAW moves or renames its bundle.
        Dl_info module{};
        if (!dladdr(&processorId, &module) || !module.dli_fname) return false;
        auto path = (std::filesystem::path(module.dli_fname).parent_path() / "hum_gain_worker").string();
        auto rate = std::to_string(static_cast<int>(sampleRate + 0.5));
        auto limit = std::to_string(maxFrames);
        char* args[]{path.data(), rate.data(), limit.data(), nullptr};

        int sockets[2];
        if (socketpair(AF_UNIX, SOCK_STREAM, 0, sockets) != 0) return false;
        const bool configured = configureSocket(sockets[0]) && configureSocket(sockets[1]) &&
                                fcntl(sockets[0], F_SETFL, O_NONBLOCK) != -1;
        posix_spawn_file_actions_t actions;
        auto result = -1;
        if (configured && posix_spawn_file_actions_init(&actions) == 0) {
            result = posix_spawn_file_actions_adddup2(&actions, sockets[1], STDIN_FILENO);
            if (result == 0) result = posix_spawn_file_actions_adddup2(&actions, sockets[1], STDOUT_FILENO);
            if (result == 0) result = posix_spawn(&pid_, path.c_str(), &actions, nullptr, args, *_NSGetEnviron());
            posix_spawn_file_actions_destroy(&actions);
        }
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

    void stop() {
        if (fd_ != -1) {
            close(fd_);
            fd_ = -1;
        }
        if (pid_ != -1) {
            // Reap even if the worker is hung. This runs outside process().
            if (waitForExit(WNOHANG) == 0) {
                kill(pid_, SIGKILL);
                waitForExit(0);
            }
            pid_ = -1;
        }
    }

    bool exchange(int32_t frames, float* audio) {
        if (fd_ == -1) return false;
        const auto bytes = 2 * static_cast<size_t>(frames) * sizeof(float);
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
    static bool configureSocket(int& fd) {
        if (fd <= STDERR_FILENO) {
            // Keep the socket out of the range used by dup2 in the child.
            const auto moved = fcntl(fd, F_DUPFD_CLOEXEC, STDERR_FILENO + 1);
            if (moved == -1) return false;
            close(fd);
            fd = moved;
        }
        constexpr int yes = 1;
        return fcntl(fd, F_SETFD, FD_CLOEXEC) != -1 &&
               setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes)) == 0;
    }

    pid_t waitForExit(int options) const {
        pid_t result;
        do {
            result = waitpid(pid_, nullptr, options);
        } while (result == -1 && errno == EINTR);
        return result;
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

    tresult PLUGIN_API setBusArrangements(SpeakerArrangement* inputs, int32 numInputs,
                                         SpeakerArrangement* outputs, int32 numOutputs) override {
        if (numInputs != 1 || numOutputs != 1 || inputs[0] != SpeakerArr::kStereo ||
            outputs[0] != SpeakerArr::kStereo) return kResultFalse;
        return AudioEffect::setBusArrangements(inputs, numInputs, outputs, numOutputs);
    }

    tresult PLUGIN_API setActive(TBool state) override {
        if (state) {
            if (processSetup.maxSamplesPerBlock <= 0 || processSetup.sampleRate <= 0) return kResultFalse;
            block_.resize(2 * static_cast<size_t>(processSetup.maxSamplesPerBlock));
            if (!worker_.start(processSetup.sampleRate, processSetup.maxSamplesPerBlock)) return kResultFalse;
        } else {
            worker_.stop();
        }
        return AudioEffect::setActive(state);
    }

    tresult PLUGIN_API setProcessing(TBool) override { return kResultOk; }
    tresult PLUGIN_API setState(IBStream*) override { return kResultOk; }
    tresult PLUGIN_API getState(IBStream*) override { return kResultOk; }

    tresult PLUGIN_API process(ProcessData& data) override {
        // Hosts can flush parameters with zero frames or absent audio buses.
        if (data.numSamples == 0 || data.numOutputs == 0 || data.numInputs == 0) return kResultOk;
        const auto frames = data.numSamples;
        auto& input = data.inputs[0];
        auto& output = data.outputs[0];
        if (data.symbolicSampleSize != kSample32 || frames < 0 || frames > processSetup.maxSamplesPerBlock ||
            input.numChannels != 2 || output.numChannels != 2 || !input.channelBuffers32 ||
            !output.channelBuffers32 || block_.size() < 2 * static_cast<size_t>(frames)) return kResultFalse;

        const auto bytes = static_cast<size_t>(frames) * sizeof(float);
        for (int ch = 0; ch < 2; ++ch) {
            if (!output.channelBuffers32[ch]) return kResultFalse;
            auto* plane = block_.data() + ch * frames;
            if (input.silenceFlags & (1u << ch)) {
                std::fill_n(plane, frames, 0.0f);
            } else {
                if (!input.channelBuffers32[ch]) return kResultFalse;
                std::memcpy(plane, input.channelBuffers32[ch], bytes);
            }
        }

        output.silenceFlags = 0;
        const auto completed = worker_.exchange(frames, block_.data());
        for (int ch = 0; ch < 2; ++ch) {
            auto* dest = output.channelBuffers32[ch];
            if (completed) {
                const auto* plane = block_.data() + ch * frames;
                std::memcpy(dest, plane, bytes);
                if (std::all_of(plane, plane + frames, [](float sample) { return sample == 0; })) {
                    output.silenceFlags |= 1u << ch;
                }
            } else {
                output.silenceFlags |= 1u << ch;
                std::fill_n(dest, frames, 0.0f);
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
