// Starts throwaway homeservers for scenarios whose app runs on another
// machine, see `tool/e2e/windows.sh`, and makes them reachable there through
// the ssh connection that script holds to it. Everything here listens on
// 127.0.0.1 only and is forwarded to the other machine's 127.0.0.1 by
// `ssh -R`: Linux takes a packet for any of its addresses in by any interface,
// so anything listening on the address of a bridge to a VM would be reachable
// from the LAN as well. The launcher ends with every server it started once
// its standard input closes, which is when the run that started it ends,
// however it ends.
//
//   dart tool/e2e/windows/launcher.dart <ssh control socket> <secret>
//       <continuwuity> <work directory> <output directory>
//
// It prints the port it listens on there, then serves, under a secret path:
//   POST   /<secret>/homeservers                 {"scenario": name} ->
//                                                {"id": id, "port": port}
//   PUT    /<secret>/homeservers/<id>/pages/...  a page to preview
//   GET    /<secret>/homeservers/<id>/asked      the paths previews asked for
//   DELETE /<secret>/homeservers/<id>
// The port each homeserver answers is one there as well.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../../integration_test/support/continuwuity.dart';
import '../../../integration_test/support/web_pages.dart';

Future<void> main(List<String> arguments) async {
  if (arguments.length != 5) {
    stderr.writeln(
      'usage: launcher.dart <ssh control socket> <secret> <continuwuity> '
      '<work directory> <output directory>',
    );
    exit(64);
  }
  final [control, secret, binary, work, output] = arguments;
  final tunnel = _Tunnel(control);
  final launcher = _Launcher(
    secret,
    binary,
    Directory(work),
    Directory(output),
    tunnel,
  );
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((request) => unawaited(launcher.answer(request)));
  stdout.writeln(await tunnel.forward('127.0.0.1:${server.port}'));
  await stdout.flush();
  await stdin.drain<void>();
  await server.close(force: true);
  await launcher.stopAll();
  exit(0);
}

/// The ssh connection to the other machine, a master that forwards are added
/// to as homeservers start.
class _Tunnel {
  _Tunnel(this._control);

  final String _control;

  /// Forwards a port on the other machine's 127.0.0.1 to [target], a host
  /// and port or a Unix socket here, and returns that port.
  Future<int> forward(String target) async {
    final result = await _ask('forward', target);
    return int.parse((result.stdout as String).trim());
  }

  Future<void> cancel(String target) => _ask('cancel', target);

  // No configuration is read: the control socket says where to, and in the
  // launcher's user namespace the system's files belong to nobody, which
  // ssh refuses.
  Future<ProcessResult> _ask(String command, String target) async {
    final arguments = ['-O', command, '-R', '0:$target'];
    final result = await Process.run('ssh', [
      '-F',
      '/dev/null',
      '-S',
      _control,
      ...arguments,
      'e2e',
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
