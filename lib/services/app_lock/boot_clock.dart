import 'dart:ffi';

import 'package:ffi/ffi.dart';

/// Time since the device started, counting the time it slept, which neither
/// setting the wall clock nor a time zone moves. The app lock measures time
/// away with it: `Stopwatch` stands still on some systems while the device
/// sleeps, and `DateTime.now` goes wherever the user sets it.
///
/// Null where the system does not answer, which whoever asks has to take for
/// "cannot tell".
Duration? readBootClock() {
  try {
    return _clockGettime();
  } on ArgumentError {
    // The library or the symbol is not there.
    return null;
  }
}

/// CLOCK_BOOTTIME, the clock of Linux that goes on during sleep.
const _sleepCountingClockId = 7;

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
