// Whether WebRTC's Linux audio device would start, asked of libpulse the way
// WebRTC asks it.
//
// WebRTC on Linux only has PulseAudio for audio (PipeWire serves it through
// pipewire-pulse) and never falls back to ALSA. When the factory starts and
// the PulseAudio context does not get ready, `adm_helpers::Init` fails an
// RTC_CHECK and aborts the whole process. So before anything touches WebRTC,
// this repeats the steps of `AudioDeviceLinuxPulse::InitPulseAudio`: load
// libpulse.so.0, connect to the default server without autospawn, wait for
// the context to get ready, and read the server's sample rate.
import 'dart:ffi';
import 'dart:isolate';

import 'package:ffi/ffi.dart';

/// Why WebRTC would not find a PulseAudio server.
enum PulseAudioProblem {
  /// libpulse.so.0 is not installed.
  noLibrary,

  /// No server took the connection, or it closed it before it was ready.
  noServer,

  /// The server answered without a sample rate.
  noSampleRate,
}

/// Runs the probe on its own isolate, since connecting blocks.
Future<PulseAudioProblem?> probePulseAudio() =>
    Isolate.run(_probePulseAudioBlocking);

const _contextNoAutospawn = 1;

const _contextReady = 4;
const _contextFailed = 5;
const _contextTerminated = 6;

const _operationRunning = 0;
const _operationDone = 1;

final class _SampleSpec extends Struct {
  @Int32()
  external int format;
  @Uint32()
  external int rate;
  @Uint8()
  external int channels;
}

final class _ServerInfo extends Struct {
  external Pointer<Utf8> userName;
  external Pointer<Utf8> hostName;
  external Pointer<Utf8> serverVersion;
  external Pointer<Utf8> serverName;
  external _SampleSpec sampleSpec;
}

typedef _ServerInfoCallback = Void Function(
  Pointer<Void>,
  Pointer<_ServerInfo>,
  Pointer<Void>,
);

class _LibPulse {
  _LibPulse(DynamicLibrary lib)
    : mainloopNew = lib
          .lookupFunction<Pointer<Void> Function(), Pointer<Void> Function()>(
            'pa_mainloop_new',
          ),
      mainloopGetApi = lib
          .lookupFunction<
            Pointer<Void> Function(Pointer<Void>),
            Pointer<Void> Function(Pointer<Void>)
          >('pa_mainloop_get_api'),
      mainloopIterate = lib
          .lookupFunction<
            Int32 Function(Pointer<Void>, Int32, Pointer<Int32>),
            int Function(Pointer<Void>, int, Pointer<Int32>)
          >('pa_mainloop_iterate'),
      mainloopFree = lib
          .lookupFunction<
            Void Function(Pointer<Void>),
            void Function(Pointer<Void>)
          >('pa_mainloop_free'),
      contextNew = lib
          .lookupFunction<
            Pointer<Void> Function(Pointer<Void>, Pointer<Utf8>),
            Pointer<Void> Function(Pointer<Void>, Pointer<Utf8>)
          >('pa_context_new'),
      contextConnect = lib
          .lookupFunction<
            Int32 Function(Pointer<Void>, Pointer<Utf8>, Int32, Pointer<Void>),
            int Function(Pointer<Void>, Pointer<Utf8>, int, Pointer<Void>)
          >('pa_context_connect'),
      contextGetState = lib
          .lookupFunction<
            Int32 Function(Pointer<Void>),
            int Function(Pointer<Void>)
          >('pa_context_get_state'),
      contextGetServerInfo = lib
          .lookupFunction<
            Pointer<Void> Function(
              Pointer<Void>,
              Pointer<NativeFunction<_ServerInfoCallback>>,
              Pointer<Void>,
            ),
            Pointer<Void> Function(
              Pointer<Void>,
              Pointer<NativeFunction<_ServerInfoCallback>>,
              Pointer<Void>,
            )
          >('pa_context_get_server_info'),
      contextDisconnect = lib
          .lookupFunction<
            Void Function(Pointer<Void>),
            void Function(Pointer<Void>)
          >('pa_context_disconnect'),
      contextUnref = lib
          .lookupFunction<
            Void Function(Pointer<Void>),
            void Function(Pointer<Void>)
          >('pa_context_unref'),
      operationGetState = lib
          .lookupFunction<
            Int32 Function(Pointer<Void>),
            int Function(Pointer<Void>)
          >('pa_operation_get_state'),
      operationUnref = lib
          .lookupFunction<
            Void Function(Pointer<Void>),
            void Function(Pointer<Void>)
          >('pa_operation_unref');

  final Pointer<Void> Function() mainloopNew;
  final Pointer<Void> Function(Pointer<Void>) mainloopGetApi;
  final int Function(Pointer<Void>, int, Pointer<Int32>) mainloopIterate;
  final void Function(Pointer<Void>) mainloopFree;
  final Pointer<Void> Function(Pointer<Void>, Pointer<Utf8>) contextNew;
  final int Function(Pointer<Void>, Pointer<Utf8>, int, Pointer<Void>)
  contextConnect;
  final int Function(Pointer<Void>) contextGetState;
  final Pointer<Void> Function(
    Pointer<Void>,
    Pointer<NativeFunction<_ServerInfoCallback>>,
    Pointer<Void>,
  )
  contextGetServerInfo;
  final void Function(Pointer<Void>) contextDisconnect;
  final void Function(Pointer<Void>) contextUnref;
  final int Function(Pointer<Void>) operationGetState;
  final void Function(Pointer<Void>) operationUnref;
}

PulseAudioProblem? _probePulseAudioBlocking() {
  final DynamicLibrary library;
  try {
    // The name WebRTC's symbol table loads.
    library = DynamicLibrary.open('libpulse.so.0');
  } on ArgumentError {
    return PulseAudioProblem.noLibrary;
  }
  final pulse = _LibPulse(library);
  final mainloop = pulse.mainloopNew();
  final name = 'Meteor audio probe'.toNativeUtf8();
  final context = pulse.contextNew(pulse.mainloopGetApi(mainloop), name);
  try {
    if (pulse.contextConnect(context, nullptr, _contextNoAutospawn, nullptr) <
        0) {
      return PulseAudioProblem.noServer;
    }
    for (;;) {
      final state = pulse.contextGetState(context);
      if (state == _contextReady) break;
      if (state == _contextFailed || state == _contextTerminated) {
        return PulseAudioProblem.noServer;
      }
      if (pulse.mainloopIterate(mainloop, 1, nullptr) < 0) {
        return PulseAudioProblem.noServer;
      }
    }
    var sampleRate = 0;
    final onServerInfo = NativeCallable<_ServerInfoCallback>.isolateLocal((
      Pointer<Void> _,
      Pointer<_ServerInfo> info,
      Pointer<Void> _,
    ) {
      if (info != nullptr) sampleRate = info.ref.sampleSpec.rate;
    });
    try {
      final operation = pulse.contextGetServerInfo(
        context,
        onServerInfo.nativeFunction,
        nullptr,
      );
      if (operation == nullptr) return PulseAudioProblem.noServer;
      try {
        while (pulse.operationGetState(operation) == _operationRunning) {
          if (pulse.mainloopIterate(mainloop, 1, nullptr) < 0) {
            return PulseAudioProblem.noServer;
          }
        }
        if (pulse.operationGetState(operation) != _operationDone) {
          return PulseAudioProblem.noServer;
        }
      } finally {
        pulse.operationUnref(operation);
      }
    } finally {
      onServerInfo.close();
    }
    return sampleRate > 0 ? null : PulseAudioProblem.noSampleRate;
  } finally {
    pulse.contextDisconnect(context);
    pulse.contextUnref(context);
    pulse.mainloopFree(mainloop);
    malloc.free(name);
  }
}
