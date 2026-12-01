@DefaultAsset('package:meteor/hub')
library;

import 'dart:ffi';
import 'dart:ui';

import 'package:ffi/ffi.dart';

@Native<Void Function(Pointer<Utf8>)>(symbol: 'meteor_set_notification_locales')
external void _setNotificationLocales(Pointer<Utf8> locales);

/// Best first and separated by commas, as Rust takes the languages to word
/// notifications in where the app's settings name none.
String notificationLocalesOf(Iterable<Locale> locales) =>
    locales.map((locale) => locale.toLanguageTag()).join(',');

/// Tells Rust, which words notifications, the languages the system prefers,
/// for a push handler: the app itself tells the language its interface shows
/// with `Hub.setNotificationLocales`.
///
/// Through `meteor_set_notification_locales` instead of `Hub`, as pushes
/// arrive on a background isolate that has no hub.
void tellNotificationLocales(Iterable<Locale> locales) {
  final told = notificationLocalesOf(locales);
  final pointer = told.toNativeUtf8();
  try {
    _setNotificationLocales(pointer);
  } finally {
    malloc.free(pointer);
  }
}
