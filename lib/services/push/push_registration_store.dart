import 'dart:convert';
import 'dart:io';

import 'package:meteor/services/atomic_file.dart';
import 'package:meteor/services/push/push_provider.dart';

/// Persists the pusher last registered with the homeserver so it can be
/// removed when the token rotates, the provider changes, or the user logs out.
class PushRegistrationStore {
  PushRegistrationStore({required this.dataDir});

  static const _fileName = 'push_registration.json';

  final String dataDir;

  File get _file => File('$dataDir${Platform.pathSeparator}$_fileName');

  Future<PushRegistration?> load() async {
    try {
      final file = _file;
      if (!await file.exists()) {
        return null;
      }
      final json = jsonDecode(await file.readAsString());
      if (json is! Map<String, Object?>) {
        return null;
      }
      final providerId = json['providerId'];
      final pushkey = json['pushkey'];
      final appId = json['appId'];
      final gatewayUrl = json['gatewayUrl'];
      if (providerId is! String ||
          pushkey is! String ||
          appId is! String ||
          gatewayUrl is! String) {
        return null;
      }
      return PushRegistration(
        providerId: providerId,
        endpoint: PushEndpoint(
          pushkey: pushkey,
          appId: appId,
          gatewayUrl: gatewayUrl,
          dataMessage: json['dataMessage'] as String?,
        ),
      );
    } catch (_) {
      return null;
    }
  }

  Future<void> save(PushRegistration registration) async {
    await writeFileAtomically(
      _file,
      jsonEncode(<String, Object?>{
        'providerId': registration.providerId,
        'pushkey': registration.endpoint.pushkey,
        'appId': registration.endpoint.appId,
        'gatewayUrl': registration.endpoint.gatewayUrl,
        'dataMessage': registration.endpoint.dataMessage,
      }),
    );
  }

  Future<void> clear() async {
    try {
      final file = _file;
      if (await file.exists()) {
        await file.delete();
      }
    } on FileSystemException {
      // Nothing to clean up.
    }
  }
}

class PushRegistration {
  const PushRegistration({required this.providerId, required this.endpoint});

  final String providerId;
  final PushEndpoint endpoint;
}
