import 'dart:ffi';
import 'dart:io';

typedef Callback = Int32 Function(Int32);
typedef NativeProbe = Int32 Function(Pointer<NativeFunction<Callback>>);
typedef DartProbe = int Function(Pointer<NativeFunction<Callback>>);

int doubleValue(int value) => value * 2;

void main(List<String> args) {
  if (args.length != 2) {
    throw ArgumentError('Usage: thread_probe <local|group> <same|foreign>');
  }
  final symbol = switch (args[1]) {
    'same' => 'call_on_current_thread',
    'foreign' => 'call_on_rust_thread',
    final other => throw ArgumentError('Unknown thread mode: $other'),
  };
  final library = DynamicLibrary.open('./libthread_probe.dylib');
  final probe = library.lookupFunction<NativeProbe, DartProbe>(symbol);
  final callable = switch (args[0]) {
    'group' => NativeCallable<Callback>.isolateGroupBound(
      doubleValue,
      exceptionalReturn: -1,
    ),
    'local' => NativeCallable<Callback>.isolateLocal(
      doubleValue,
      exceptionalReturn: -1,
    ),
    final other => throw ArgumentError('Unknown callable mode: $other'),
  };
  try {
    final result = probe(callable.nativeFunction);
    stdout.writeln('result=$result');
    if (result != 42) exitCode = 1;
  } finally {
    callable.close();
  }
}
