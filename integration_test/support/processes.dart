import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart' show StringUtf8Pointer, Utf8, calloc, malloc;

import 'e2e_environment.dart';

/// Starts [executable] as [Process.start] does. Dart starts no processes on
/// iOS, while the simulator, whose apps are processes of the Mac, does let
/// them start others, so there it is started by `posix_spawn`, with its
/// standard streams going through named pipes in the scenario's work
/// directory.
Future<Process> startProcess(String executable, List<String> arguments) =>
    Platform.isIOS
    ? spawnProcess(executable, arguments, E2eEnvironment.workDir)
    : Process.start(executable, arguments);

/// Starts [executable] by `posix_spawn`, with named pipes in a new directory
/// under [pipesIn] for its standard streams, as [startProcess] does on iOS.
/// Linux runs it as well, so that tests check it there.
Future<Process> spawnProcess(
  String executable,
  List<String> arguments,
  Directory pipesIn,
) => _SpawnedProcess.start(executable, arguments, pipesIn);

class _SpawnedProcess implements Process {
  _SpawnedProcess._(this.pid, this.stdin, this.stdout, this.stderr)
    : exitCode = Isolate.run(() => _waitForExit(pid));

  @override
  final int pid;

  @override
  final IOSink stdin;

  @override
  final Stream<List<int>> stdout;

  @override
  final Stream<List<int>> stderr;

  @override
  final Future<int> exitCode;

  static Future<_SpawnedProcess> start(
    String executable,
    List<String> arguments,
    Directory pipesIn,
  ) async {
    final pipes = await pipesIn.createTemp('process');
    final [input, output, errors] = [
      for (final name in ['stdin', 'stdout', 'stderr']) '${pipes.path}/$name',
    ];
    for (final pipe in [input, output, errors]) {
      _check('mkfifo', _withPath(pipe, (path) => _mkfifo(path, 0x180)));
    }
    // Opening one end of a named pipe waits for the other end, and the
    // child opens its ends before posix_spawn returns, so this side's are
    // held open by descriptors that wait for nothing. The output's stay
    // until the child ends, as the streams only open theirs once they are
    // listened to, and the child must not write into a pipe no one has
    // open; the input's only until the sink opened its end, so that the
    // child sees the end of its input once the sink is closed. None of them
    // go to the child, which would otherwise hold its own input open, and
    // keep reading it after this process is gone.
    final inputHeld = _open(input, _readWrite | _closeOnExec);
    final outputsHeld = [
      _open(output, _readOnly | _nonBlocking | _closeOnExec),
      _open(errors, _readOnly | _nonBlocking | _closeOnExec),
    ];
    final int pid;
    final RandomAccessFile inputEnd;
    try {
      pid = _spawn(executable, arguments, input, output, errors);
      inputEnd = await File(input).open(mode: FileMode.writeOnly);
    } catch (_) {
      outputsHeld.forEach(_close);
      rethrow;
    } finally {
      _close(inputHeld);
    }
    final process = _SpawnedProcess._(
      pid,
      IOSink(_FileConsumer(inputEnd)),
      File(output).openRead(),
      File(errors).openRead(),
    );
    unawaited(process.exitCode.whenComplete(() => outputsHeld.forEach(_close)));
    return process;
  }

  static int _spawn(
    String executable,
    List<String> arguments,
    String input,
    String output,
    String errors,
  ) {
    final actions = calloc<Uint8>(_fileActionsSize).cast<Void>();
    final pid = calloc<Int32>();
    final argv = calloc<Pointer<Utf8>>(arguments.length + 2);
    final strings = <Pointer<Utf8>>[];
    Pointer<Utf8> string(String value) {
      final pointer = value.toNativeUtf8();
      strings.add(pointer);
      return pointer;
    }

    try {
      _checkReturned('posix_spawn_file_actions_init', _actionsInit(actions));
      for (final (descriptor, path, flags) in [
        (0, input, _readOnly),
        (1, output, _writeOnly),
        (2, errors, _writeOnly),
      ]) {
        _checkReturned(
          'posix_spawn_file_actions_addopen',
          _addOpen(actions, descriptor, string(path), flags, 0),
        );
      }
      argv[0] = string(executable);
      for (final (index, argument) in arguments.indexed) {
        argv[index + 1] = string(argument);
      }
      _checkReturned(
        'posix_spawn',
        _posixSpawn(pid, argv[0], actions, nullptr, argv, _environment().value),
      );
      return pid.value;
    } finally {
      _actionsDestroy(actions);
      strings.forEach(malloc.free);
      calloc
        ..free(argv)
        ..free(pid)
        ..free(actions);
    }
  }

  /// Waits for the process to end, on an isolate of its own, as waiting
  /// blocks, and gives its status as [Process.exitCode] does.
  static int _waitForExit(int pid) {
    final status = calloc<Int32>();
    try {
      while (_waitpid(pid, status, 0) < 0) {
        // Interrupted by a signal; any other error is one of the pid.
        if (_errno().value != _interrupted) {
          throw OSError('waitpid failed', _errno().value);
        }
      }
      final value = status.value;
      final signal = value & 0x7f;
      return signal == 0 ? (value >> 8) & 0xff : -signal;
    } finally {
      calloc.free(status);
    }
  }

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) =>
      _kill(pid, signal.signalNumber) == 0;
}

/// Writes what an [IOSink] is given to a file opened for writing.
class _FileConsumer implements StreamConsumer<List<int>> {
  _FileConsumer(this._file);

  final RandomAccessFile _file;

  @override
  Future<void> addStream(Stream<List<int>> stream) async {
    await for (final bytes in stream) {
      await _file.writeFrom(bytes);
    }
  }

  @override
  Future<void> close() => _file.close();
}

T _withPath<T>(String path, T Function(Pointer<Utf8> path) use) {
  final pointer = path.toNativeUtf8();
  try {
    return use(pointer);
  } finally {
    malloc.free(pointer);
  }
}

int _open(String path, int flags) {
  final descriptor = _withPath(path, (pointer) => _openC(pointer, flags));
  _check('open', descriptor);
  return descriptor;
}

/// Throws for -1 from a call of libc, with the error in errno.
void _check(String function, int result) {
  if (result == -1) {
    throw ProcessException(function, const [], 'failed', _errno().value);
  }
}

/// Throws for an error a call of libc returns, as posix_spawn does.
void _checkReturned(String function, int error) {
  if (error != 0) {
    throw ProcessException(function, const [], 'failed', error);
  }
}

const _readOnly = 0x0000;
const _writeOnly = 0x0001;
const _readWrite = 0x0002;
final _nonBlocking = Platform.isLinux ? 0x800 : 0x0004;
final _closeOnExec = Platform.isLinux ? 0x80000 : 0x1000000;
const _interrupted = 4;

/// The size of a `posix_spawn_file_actions_t`, which glibc defines as a
/// struct and Darwin as a pointer.
final _fileActionsSize = Platform.isLinux ? 80 : sizeOf<Pointer<Void>>();

final _libc = DynamicLibrary.process();

final _mkfifo = _libc
    .lookupFunction<
      Int Function(Pointer<Utf8>, Uint32),
      int Function(Pointer<Utf8>, int)
    >('mkfifo');

final _openC = _libc
    .lookupFunction<
      Int Function(Pointer<Utf8>, Int),
      int Function(Pointer<Utf8>, int)
    >('open');

final _close = _libc.lookupFunction<Int Function(Int), int Function(int)>(
  'close',
);

final _actionsInit = _libc
    .lookupFunction<Int Function(Pointer<Void>), int Function(Pointer<Void>)>(
      'posix_spawn_file_actions_init',
    );

final _actionsDestroy = _libc
    .lookupFunction<Int Function(Pointer<Void>), int Function(Pointer<Void>)>(
      'posix_spawn_file_actions_destroy',
    );

final _addOpen = _libc
    .lookupFunction<
      Int Function(Pointer<Void>, Int, Pointer<Utf8>, Int, Uint32),
      int Function(Pointer<Void>, int, Pointer<Utf8>, int, int)
    >('posix_spawn_file_actions_addopen');

final _posixSpawn = _libc
    .lookupFunction<
      Int Function(
        Pointer<Int32>,
        Pointer<Utf8>,
        Pointer<Void>,
        Pointer<Void>,
        Pointer<Pointer<Utf8>>,
        Pointer<Pointer<Utf8>>,
      ),
      int Function(
        Pointer<Int32>,
        Pointer<Utf8>,
        Pointer<Void>,
        Pointer<Void>,
        Pointer<Pointer<Utf8>>,
        Pointer<Pointer<Utf8>>,
      )
    >('posix_spawn');

/// The process's environment, which the child gets as well.
Pointer<Pointer<Pointer<Utf8>>> _environment() => Platform.isLinux
    ? _libc.lookup<Pointer<Pointer<Utf8>>>('environ')
    : _nsGetEnviron();

final _nsGetEnviron = _libc
    .lookupFunction<
      Pointer<Pointer<Pointer<Utf8>>> Function(),
      Pointer<Pointer<Pointer<Utf8>>> Function()
    >('_NSGetEnviron');

final _waitpid = _libc
    .lookupFunction<
      Int32 Function(Int32, Pointer<Int32>, Int),
      int Function(int, Pointer<Int32>, int)
    >('waitpid');

final _kill = _libc
    .lookupFunction<Int Function(Int32, Int), int Function(int, int)>('kill');

final _errno = _libc
    .lookupFunction<Pointer<Int> Function(), Pointer<Int> Function()>(
      Platform.isLinux ? '__errno_location' : '__error',
    );
