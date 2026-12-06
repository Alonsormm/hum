#import <Cocoa/Cocoa.h>
#import <FlutterMacOS/FlutterMacOS.h>

#include <cstdio>
#include <thread>

extern "C" void probe_publish_input();
extern "C" int probe_status();

int main(int argc, const char* argv[]) {
    @autoreleasepool {
        if (argc != 2) return 2;
        [NSApplication sharedApplication];
        NSBundle* bundle = [NSBundle bundleWithPath:@(argv[1])];
        if (!bundle) {
            std::fprintf(stderr, "Could not load the Flutter AOT app bundle\n");
            return 1;
        }
        FlutterDartProject* project =
            [[FlutterDartProject alloc] initWithPrecompiledDartBundle:bundle];
        FlutterEngine* engine = [[FlutterEngine alloc] initWithName:@"hum-embed-probe"
                                                            project:project
                                             allowHeadlessExecution:YES];
        if (![engine runWithEntrypoint:nil]) {
            std::fprintf(stderr, "Could not start the headless Flutter engine\n");
            return 1;
        }

        // Model a native host producer. It publishes a block and leaves
        // immediately. The probe's main thread drives the Cocoa event loop.
        std::thread producer(probe_publish_input);
        NSDate* deadline = [NSDate dateWithTimeIntervalSinceNow:5];
        while (probe_status() == 0 && [deadline timeIntervalSinceNow] > 0) {
            [[NSRunLoop currentRunLoop]
                     runMode:NSDefaultRunLoopMode
                  beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
        }
        producer.join();
        const int status = probe_status();
        [engine shutDownEngine];
        if (status != 1) {
            const char* errors[] = {"no output", "sample mismatch", "main-thread DSP"};
            std::fprintf(stderr, "Headless probe failed (%s)\n", errors[-status]);
            return 1;
        }
        std::puts("Headless Flutter AOT Hum: 64 stereo frames matched gain 0.5 on a child isolate.");
    }
    return 0;
}
