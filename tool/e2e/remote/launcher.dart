// Starts throwaway homeservers for scenarios whose app runs on another
// machine, see `tool/e2e/remote.sh`, and makes them reachable there through
// the ssh connection that script holds to it. Everything here listens on
// 127.0.0.1 only and is forwarded to the other machine's 127.0.0.1 by
// `ssh -R`: Linux takes a packet for any of its addresses in by any interface,
// so anything listening on the address of a bridge to a VM would be reachable
// from the LAN as well. The launcher ends with every server it started once
// its standard input closes, which is when the run that started it ends,
// however it ends.
//
//   dart tool/e2e/remote/launcher.dart <ssh control socket> <secret>
//       <continuwuity> <work directory> <output directory> [<adb serial>]
//
// With an adb serial, the app runs on that Android device of the other
// machine, and each port forwarded there is forwarded on to a port of the
// device's 127.0.0.1 by `adb reverse`, which is the one the app is given:
// one free there may be taken on the device. Each forward it made is written
// to the record file there that tool/e2e/android/emulator.sh made, so that
// one it could not remove itself is removed when the run ends, and only one
// that still leads where it made it lead: the adb server is shared.
//
// It prints the port it is reached on there, then serves, under a secret path:
//   POST   /<secret>/homeservers                 {"scenario": name} ->
//                                                {"id": id, "port": port}
//   PUT    /<secret>/homeservers/<id>/pages/...  a page to preview
//   GET    /<secret>/homeservers/<id>/asked      the paths previews asked for
//   DELETE /<secret>/homeservers/<id>
// The port each homeserver answers is one there as well, or the device's.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../../integration_test/support/continuwuity.dart';
import '../../../integration_test/support/web_pages.dart';

Future<void> main(List<String> arguments) async {
  if (arguments.length != 5 && arguments.length != 7) {
    stderr.writeln(
      'usage: launcher.dart <ssh control socket> <secret> <continuwuity> '
      '<work directory> <output directory> [<adb serial> <reverse record>]',
    );
    exit(64);
  }
  final [control, secret, binary, work, output, ...android] = arguments;
  final tunnel = _Tunnel(
    control,
    android.isEmpty ? null : (serial: android[0], record: android[1]),
  );
  final launcher = _Launcher(
    secret,
    binary,
    Directory(work),
    Directory(output),
    tunnel,
  );
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((request) => unawaited(launcher.answer(request)));
  final address = '127.0.0.1:${server.port}';
  stdout.writeln(await tunnel.forward(address));
  await stdout.flush();
  await stdin.drain<void>();
  await server.close(force: true);
  await launcher.stopAll();
  await tunnel.cancel(address);
  exit(0);
}

/// The ssh connection to the other machine, a master that forwards are added
/// to as homeservers start, and on to [_device] there, if any.
class _Tunnel {
  _Tunnel(this._control, this._device);

  final String _control;
  final ({String serial, String record})? _device;
  final _ports = <String, ({int there, int? device})>{};

  /// Ports on the device are taken from above the range its system hands
  /// out to sockets that bind none in particular, which the app's own may.
  /// adb could pick one itself, but its server then refuses, and dies of,
  /// every connection to it.
  var _nextDevicePort = 61000;

  /// Forwards a port on the other machine's 127.0.0.1, and one of the
  /// device's, to [target], a host and port or a Unix socket here, and
  /// returns the port the app reaches it on.
  Future<int> forward(String target) async {
    final result = await _ssh(['-O', 'forward', '-R', '0:$target', 'e2e']);
    final there = int.parse((result.stdout as String).trim());
    _ports[target] = (there: there, device: null);
    final device = _device;
    if (device == null) {
      return there;
    }
    final taken = await _listeningOn(device.serial);
    while (taken.contains(_nextDevicePort)) {
      _nextDevicePort++;
    }
    if (_nextDevicePort > 65535) {
      throw StateError('no port left on $device');
    }
    final onDevice = _nextDevicePort++;
    await _ssh([
      'e2e',
      'adb',
      '-s',
      device.serial,
      'reverse',
      '--no-rebind',
      'tcp:$onDevice',
      'tcp:$there',
    ]);
    _ports[target] = (there: there, device: onDevice);
    await _ssh(['e2e', "echo 'tcp:$onDevice tcp:$there' >>'${device.record}'"]);
    return onDevice;
  }

  /// The TCP ports something listens on on [device].
  Future<Set<int>> _listeningOn(String device) async {
    final result = await _ssh([
      'e2e',
      'adb',
      '-s',
      device,
      'shell',
      'cat',
      '/proc/net/tcp',
      '/proc/net/tcp6',
    ]);
    // Lines of `sl local_address rem_address st ...`, in which a listening
    // socket's state is 0A.
    return {
      for (final line in (result.stdout as String).split('\n'))
        if (line.trim().split(RegExp(r'\s+')) case [
          _,
          final local,
          _,
          '0A',
          ...,
        ])
          int.parse(local.split(':').last, radix: 16),
    };
  }

  Future<void> cancel(String target) async {
    final ports = _ports.remove(target);
    if ((_device, ports) case (
      final device?,
      (:final there, device: final onDevice?),
    )) {
      await _removeReverse(device, 'tcp:$onDevice', 'tcp:$there');
    }
    await _ssh(['-O', 'cancel', '-R', '0:$target', 'e2e']);
  }

  /// Removes the reverse forward of [forward] on the device if it still
  /// leads to [target], and drops it from the record either way.
  Future<void> _removeReverse(
    ({String serial, String record}) device,
    String forward,
    String target,
  ) async {
    final list = await _ssh([
      'e2e',
      'adb',
      '-s',
      device.serial,
      'reverse',
      '--list',
    ]);
    // Lines of `<transport> <device port> <target>`.
    final isOurs = (list.stdout as String)
        .split('\n')
        .map((line) => line.trim().split(RegExp(r'\s+')))
        .any(
          (fields) =>
              fields.length == 3 && fields[1] == forward && fields[2] == target,
        );
    if (isOurs) {
      await _ssh([
        'e2e',
        'adb',
        '-s',
        device.serial,
        'reverse',
        '--remove',
        forward,
      ]);
    }
    final record = device.record;
    await _ssh([
      'e2e',
      "grep -vxF '$forward $target' '$record' >'$record.new'; "
          "mv '$record.new' '$record'",
    ]);
  }

  // No configuration is read: the control socket says where to, and in the
  // launcher's user namespace the system's files belong to nobody, which
  // ssh refuses.
  Future<ProcessResult> _ssh(List<String> arguments) async {
    final result = await Process.run('ssh', [
      '-F',
      '/dev/null',
      '-o',
      'BatchMode=yes',
      '-S',
      _control,
      ...arguments,
    ]);
    if (result.exitCode != 0) {
      throw ProcessException(
        'ssh',
        arguments,
        '${result.stderr}',
        result.exitCode,
      );
    }
    return result;
  }
}

class _Launcher {
  _Launcher(this._secret, this._binary, this._work, this._output, this._tunnel);

  final String _secret;
  final String _binary;
  final Directory _work;
  final Directory _output;
  final _Tunnel _tunnel;
  final _servers = <int, _Homeserver>{};
  var _nextId = 1;

  static final _scenarioName = RegExp(r'^[a-z0-9_]+$');

  Future<void> answer(HttpRequest request) async {
    final response = request.response;
    try {
      final segments = [
        for (final segment in request.uri.pathSegments)
          if (segment.isNotEmpty) segment,
      ];
      if (segments.length < 2 ||
          segments[0] != _secret ||
          segments[1] != 'homeservers') {
        response.statusCode = HttpStatus.notFound;
        return;
      }
      final route = segments.skip(2).toList();
      switch ((request.method, route)) {
        case ('POST', []):
          final body = await utf8.decodeStream(request);
          final scenario =
              (jsonDecode(body) as Map<String, Object?>)['scenario'];
          if (scenario is! String || !_scenarioName.hasMatch(scenario)) {
            response.statusCode = HttpStatus.badRequest;
            return;
          }
          final id = _nextId++;
          final server = await _Homeserver.start(
            binary: _binary,
            dir: Directory('${_work.path}/$scenario-$id'),
            log: File('${_output.path}/$scenario/homeserver.log'),
            tunnel: _tunnel,
          );
          _servers[id] = server;
          response.write(jsonEncode({'id': id, 'port': server.port}));
        case ('PUT', [final id, 'pages', ...final path])
            when _servers[int.tryParse(id)] != null:
          final type = request.headers.contentType ?? ContentType.binary;
          final body = await request.expand((chunk) => chunk).toList();
          await _servers[int.parse(id)]!.pages.serve(
            '/${path.join('/')}',
            type,
            body,
          );
        case ('GET', [final id, 'asked'])
            when _servers[int.tryParse(id)] != null:
          final asked = await _servers[int.parse(id)]!.pages.asked();
          response.write(jsonEncode(asked));
        case ('DELETE', [final id]) when _servers[int.tryParse(id)] != null:
          await _servers.remove(int.parse(id))!.stop();
        default:
          response.statusCode = HttpStatus.notFound;
      }
    } catch (error) {
      response.statusCode = HttpStatus.internalServerError;
      response.write('$error');
    } finally {
      await response.close();
    }
  }

  Future<void> stopAll() async {
    for (final server in _servers.values) {
      await server.stop();
    }
    _servers.clear();
  }
}

class _Homeserver {
  _Homeserver._(
    this._dir,
    this._server,
    this._tunnel,
    this.port,
    this.pages,
    this._log,
  );

  final Directory _dir;
  final Continuwuity _server;
  final _Tunnel _tunnel;
  final LocalWebPages pages;
  final IOSink _log;

  /// Where the server answers on the other machine.
  final int port;

  static Future<_Homeserver> start({
    required String binary,
    required Directory dir,
    required File log,
    required _Tunnel tunnel,
  }) async {
    await dir.create(recursive: true);
    await log.parent.create(recursive: true);
    final logSink = log.openWrite();
    final pages = await LocalWebPages.start();
    final Continuwuity server;
    final int port;
    try {
      server = await Continuwuity.start(
        binary: binary,
        dir: dir,
        pagesProxy: pages.proxy,
        log: logSink,
      );
    } catch (_) {
      await pages.close();
      await logSink.close();
      rethrow;
    }
    try {
      port = await tunnel.forward(server.socket);
    } catch (_) {
      await server.stop();
      await pages.close();
      await logSink.close();
      rethrow;
    }
    return _Homeserver._(dir, server, tunnel, port, pages, logSink);
  }

  Future<void> stop() async {
    await _tunnel.cancel(_server.socket);
    await _server.stop();
    await pages.close();
    await _log.close();
    await _dir.delete(recursive: true);
  }
}
