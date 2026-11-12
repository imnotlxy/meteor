import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

/// Time since the device started, counting the time it slept, which neither
/// setting the wall clock nor a time zone moves. The app lock measures time
/// away with it: `Stopwatch` stands still on some systems while the device
/// sleeps, and `DateTime.now` goes wherever the user sets it.
///
/// Null where the system does not answer, which whoever asks has to take for
/// "cannot tell". This file stays free of Flutter, so `dart run
/// tool/boot_clock_check.dart` can try it on a system `flutter test` does not
/// run on.
Duration? readBootClock() {
  try {
    return Platform.isWindows ? _tickCount() : _clockGettime();
  } on ArgumentError {
    // The library or the symbol is not there.
    return null;
  }
}

/// CLOCK_BOOTTIME where Linux has it under that name, and CLOCK_MONOTONIC on
/// Apple's systems, where that is the clock that goes on during sleep.
int get _sleepCountingClockId => Platform.isIOS || Platform.isMacOS ? 6 : 7;

final class _Timespec extends Struct {
  @Long()
  external int seconds;
  @Long()
  external int nanoseconds;
}

typedef _ClockGettimeNative = Int Function(Int, Pointer<_Timespec>);
typedef _ClockGettime = int Function(int, Pointer<_Timespec>);

Duration? _clockGettime() {
  final clockGettime = DynamicLibrary.process()
      .lookupFunction<_ClockGettimeNative, _ClockGettime>('clock_gettime');
  final time = calloc<_Timespec>();
  try {
    if (clockGettime(_sleepCountingClockId, time) != 0) {
      return null;
    }
    return Duration(
      seconds: time.ref.seconds,
      microseconds: time.ref.nanoseconds ~/ 1000,
    );
  } finally {
    calloc.free(time);
  }
}

Duration? _tickCount() {
  final getTickCount64 = DynamicLibrary.open('kernel32.dll')
      .lookupFunction<Uint64 Function(), int Function()>('GetTickCount64');
  return Duration(milliseconds: getTickCount64());
}
