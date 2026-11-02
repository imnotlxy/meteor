/// Firebase Cloud Messaging push transport for Android, iOS and macOS.
///
/// Kept out of the app's default dependencies so builds that do not need FCM
/// (Windows, Linux, F-Droid) contain no Firebase code at all.
library;

export 'package:firebase_messaging/firebase_messaging.dart'
    show BackgroundMessageHandler, RemoteMessage;

export 'src/fcm_push_provider.dart';
