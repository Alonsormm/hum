#include <clap/clap.h>

#include <dlfcn.h>
#include <math.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum { CHANNELS = 2, LATENCY = 64, MAX_BLOCK = 512, FIXTURE_FRAMES = 8192 };

typedef struct {
    uint32_t sample_rate;
    uint32_t frames;
    float *planes;
} Fixture;

typedef struct {
    const clap_plugin_t *plugin;
    const Fixture *fixture;
} AudioTest;

static _Thread_local bool audio_thread;

static void require(bool condition, const char *message) {
    if (!condition) {
        fprintf(stderr, "%s\n", message);
        exit(EXIT_FAILURE);
    }
}

static bool CLAP_ABI is_main_thread(const clap_host_t *host) {
    (void)host;
    return pthread_main_np() != 0;
}

static bool CLAP_ABI is_audio_thread(const clap_host_t *host) {
    (void)host;
    return audio_thread;
}

static const void *CLAP_ABI host_extension(const clap_host_t *host, const char *id) {
    (void)host;
    static const clap_host_thread_check_t threads = {is_main_thread, is_audio_thread};
    return strcmp(id, CLAP_EXT_THREAD_CHECK) == 0 ? &threads : NULL;
}

static void CLAP_ABI ignore_request(const clap_host_t *host) {
    (void)host;
}

static uint32_t CLAP_ABI no_events(const clap_input_events_t *events) {
    (void)events;
    return 0;
}

static const clap_event_header_t *CLAP_ABI no_event(const clap_input_events_t *events, uint32_t index) {
    (void)events;
    (void)index;
    return NULL;
}

static bool CLAP_ABI ignore_event(const clap_output_events_t *events, const clap_event_header_t *event) {
    (void)events;
    (void)event;
    return true;
}

static Fixture gain_fixture(uint32_t sample_rate) {
    Fixture fixture = {sample_rate, FIXTURE_FRAMES, malloc(4 * FIXTURE_FRAMES * sizeof(float))};
    require(fixture.planes != NULL, "Could not allocate the gain fixture.");
    for (uint32_t channel = 0; channel < CHANNELS; ++channel) {
        for (uint32_t frame = 0; frame < fixture.frames; ++frame) {
            const float sample = (float)((int)((frame * 5 + channel * 19) % 61) - 30) / 32.0f;
            fixture.planes[channel * fixture.frames + frame] = sample;
            fixture.planes[(CHANNELS + channel) * fixture.frames + frame] = 0.5f * sample;
        }
    }
    return fixture;
}

static Fixture read_fixture(const char *path) {
    FILE *file = fopen(path, "rb");
    require(file != NULL, "Could not open the Hum fixture.");
    uint32_t header[2];
    require(fread(header, sizeof(uint32_t), 2, file) == 2, "Missing fixture header.");
    require(header[0] > 0 && header[1] > 0 && header[1] <= (1 << 20) && header[1] % LATENCY == 0,
            "Expected a sample rate and complete Hum vectors in the fixture.");
    Fixture fixture = {header[0], header[1], malloc((size_t)4 * header[1] * sizeof(float))};
    require(fixture.planes != NULL, "Could not allocate the Hum fixture.");
    require(fread(fixture.planes, sizeof(float), (size_t)4 * fixture.frames, file) == 4 * fixture.frames &&
                fgetc(file) == EOF && !ferror(file),
            "Unexpected fixture size.");
    fclose(file);
    return fixture;
}

static void verify_schedule(const AudioTest *test, bool variable) {
    const clap_plugin_t *plugin = test->plugin;
    const Fixture *fixture = test->fixture;
    static const uint32_t block_sizes[] = {1, 17, 63, 64, 127, 128, 255, 256, 511, MAX_BLOCK};
    const clap_input_events_t input_events = {.size = no_events, .get = no_event};
    const clap_output_events_t output_events = {.try_push = ignore_event};
    const uint32_t total = fixture->frames + LATENCY;
    uint32_t blocks = 0;
    float max_error = 0;

    require(plugin->start_processing(plugin), "Could not start CLAP processing.");
    for (uint32_t offset = 0; offset < total; ++blocks) {
        uint32_t count = variable ? block_sizes[blocks % (sizeof(block_sizes) / sizeof(block_sizes[0]))] : LATENCY;
        if (count > total - offset) count = total - offset;

        float input[CHANNELS][MAX_BLOCK], output[CHANNELS][MAX_BLOCK];
        float *input_planes[] = {input[0], input[1]};
        float *output_planes[] = {output[0], output[1]};
        const bool in_place = (blocks % 2) != 0;
        clap_audio_buffer_t audio_in = {.data32 = input_planes, .channel_count = CHANNELS};
        clap_audio_buffer_t audio_out = {
            .data32 = in_place ? input_planes : output_planes,
            .channel_count = CHANNELS,
        };
        for (uint32_t channel = 0; channel < CHANNELS; ++channel) {
            for (uint32_t frame = 0; frame < count; ++frame) {
                const uint32_t index = offset + frame;
                input[channel][frame] = index < fixture->frames
                    ? fixture->planes[channel * fixture->frames + index] : 0;
                output[channel][frame] = NAN;
            }
        }
        const clap_process_t process = {
            .steady_time = offset,
            .frames_count = count,
            .audio_inputs = &audio_in,
            .audio_outputs = &audio_out,
            .audio_inputs_count = 1,
            .audio_outputs_count = 1,
            .in_events = &input_events,
            .out_events = &output_events,
        };
        require(plugin->process(plugin, &process) != CLAP_PROCESS_ERROR, "CLAP processing returned an error.");
        for (uint32_t channel = 0; channel < CHANNELS; ++channel) {
            for (uint32_t frame = 0; frame < count; ++frame) {
                const uint32_t index = offset + frame;
                const float expected = index < LATENCY ? 0
                    : fixture->planes[(CHANNELS + channel) * fixture->frames + index - LATENCY];
                const float actual = audio_out.data32[channel][frame];
                const float error = fabsf(actual - expected);
                if (!(error <= 1.0e-7f)) {
                    fprintf(stderr, "CLAP channel %u frame %u: expected %.9g, got %.9g\n",
                            channel, index, (double)expected, (double)actual);
                    exit(EXIT_FAILURE);
                }
                max_error = fmaxf(max_error, error);
            }
        }
        offset += count;
    }
    plugin->stop_processing(plugin);
    printf("CLAP %u Hz: %u stereo frames matched after %u samples of latency (%u %s blocks, max absolute error %g)\n",
           fixture->sample_rate, fixture->frames, LATENCY, blocks, variable ? "variable" : "aligned",
           (double)max_error);
}

static void *run_audio_test(void *arg) {
    audio_thread = true;
    const AudioTest *test = arg;
    verify_schedule(test, false);
    test->plugin->reset(test->plugin);
    verify_schedule(test, true);
    return NULL;
}

static void verify_fixture(const clap_plugin_t *plugin, const Fixture *fixture) {
    require(plugin->activate(plugin, fixture->sample_rate, 1, MAX_BLOCK), "Could not activate the CLAP effect.");
    const clap_plugin_latency_t *latency = plugin->get_extension(plugin, CLAP_EXT_LATENCY);
    require(latency != NULL && latency->get(plugin) == LATENCY, "Expected 64 samples of declared CLAP latency.");
    AudioTest test = {plugin, fixture};
    pthread_t thread;
    require(pthread_create(&thread, NULL, run_audio_test, &test) == 0, "Could not start the audio thread.");
    require(pthread_join(thread, NULL) == 0, "Could not join the audio thread.");
    plugin->deactivate(plugin);
}

int main(int argc, char **argv) {
    if (argc != 2 && argc != 3) {
        fprintf(stderr, "Usage: %s /path/to/HumGain.clap [fixture.bin]\n", argv[0]);
        return EXIT_FAILURE;
    }
    char binary[4096];
    const int length = snprintf(binary, sizeof(binary), "%s/Contents/MacOS/HumGain", argv[1]);
    require(length > 0 && (size_t)length < sizeof(binary), "CLAP bundle path is too long.");
    void *library = dlopen(binary, RTLD_NOW | RTLD_LOCAL);
    if (library == NULL) require(false, dlerror());
    const clap_plugin_entry_t *entry = dlsym(library, "clap_entry");
    require(entry != NULL && clap_version_is_compatible(entry->clap_version), "Missing compatible CLAP entry.");
    require(entry->init(argv[1]), "Could not initialize the CLAP entry.");
    const clap_plugin_factory_t *factory = entry->get_factory(CLAP_PLUGIN_FACTORY_ID);
    require(factory != NULL && factory->get_plugin_count(factory) == 1, "Expected one CLAP effect.");
    const clap_plugin_descriptor_t *descriptor = factory->get_plugin_descriptor(factory, 0);
    require(descriptor != NULL, "Missing CLAP effect descriptor.");
    const clap_host_t host = {
        .clap_version = CLAP_VERSION,
        .name = "Hum verification host",
        .version = "1",
        .get_extension = host_extension,
        .request_restart = ignore_request,
        .request_process = ignore_request,
        .request_callback = ignore_request,
    };
    const clap_plugin_t *plugin = factory->create_plugin(factory, &host, descriptor->id);
    require(plugin != NULL && plugin->init(plugin), "Could not initialize the CLAP effect.");
    if (argc == 3) {
        const Fixture fixture = read_fixture(argv[2]);
        verify_fixture(plugin, &fixture);
        free(fixture.planes);
    } else {
        const Fixture at_44100 = gain_fixture(44100), at_48000 = gain_fixture(48000);
        verify_fixture(plugin, &at_44100);
        verify_fixture(plugin, &at_48000);
        free(at_44100.planes);
        free(at_48000.planes);
    }
    plugin->destroy(plugin);
    entry->deinit();
    dlclose(library);
    return EXIT_SUCCESS;
}
