import 'dart:ffi';
import 'dart:io';

typedef Callback = Int32 Function(Int32);
typedef NativeProbe = Int32 Function(Pointer<NativeFunction<Callback>>);
typedef DartProbe = int Function(Pointer<NativeFunction<Callback>>);

int doubleValue(int value) => value * 2;

void main(List<String> args) {
  final library = DynamicLibrary.open('./libthread_probe.dylib');
  final probe = library.lookupFunction<NativeProbe, DartProbe>(
    args[1] == 'same' ? 'call_on_current_thread' : 'call_on_rust_thread',
  );
  final callable = args[0] == 'group'
      ? NativeCallable<Callback>.isolateGroupBound(
          doubleValue,
          exceptionalReturn: -1,
        )
      : NativeCallable<Callback>.isolateLocal(
          doubleValue,
          exceptionalReturn: -1,
        );
  try {
    final result = probe(callable.nativeFunction);
    stdout.writeln('result=$result');
    if (result != 42) exitCode = 1;
  } finally {
    callable.close();
  }
}
