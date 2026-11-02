import 'package:meteor/services/push/push_provider.dart';

/// A push transport that only some builds compile in, such as FCM (see
/// `fcm_registration.dart`). The app reaches it only through this type, so a
/// build without it has no reference to the transport's SDK.
class PushTransport {
  const PushTransport({
    required this.createProvider,
    required this.beforeRunApp,
  });

  final PushProvider Function() createProvider;

  /// Runs in `main()` before `runApp`, e.g. to register a handler for pushes
  /// delivered while the app is not running.
  final Future<void> Function() beforeRunApp;
}
