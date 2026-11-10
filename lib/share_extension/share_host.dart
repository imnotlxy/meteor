import 'package:flutter/services.dart';
import 'package:meteor/models/shared_content.dart';

/// The native side of the share extension, which reads what the other app
/// gave and ends the extension.
class ShareHost {
  const ShareHost();

  static const channel = MethodChannel('cc.lxy.meteor/share_extension');

  /// Where the app keeps its accounts and settings.
  Future<String> dataDir() async =>
      (await channel.invokeMethod<String>('dataDir'))!;

  /// Completes once every shared item is read and its files are copied,
  /// which takes a while for a large video.
  Future<SharedContent> load() async => SharedContent.fromMap(
    (await channel.invokeMapMethod<Object?, Object?>('load'))!,
  );

  /// Closes the sheet after everything was sent.
  Future<void> done() => channel.invokeMethod<void>('done');

  /// Closes the sheet with nothing more sent.
  Future<void> cancel() => channel.invokeMethod<void>('cancel');
}
