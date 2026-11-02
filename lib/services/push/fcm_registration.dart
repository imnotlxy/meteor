import 'package:meteor/services/push/push_transport.dart';

/// Firebase Cloud Messaging, when this build includes it.
///
/// The committed tree has no Firebase at all, so this is `null` and FCM is not
/// offered. `just fcm` (`tool/fcm.sh enable`) replaces this file with one
/// backed by `packages/meteor_fcm` for Play Store, iOS and macOS builds.
PushTransport? get fcmTransport => null;
