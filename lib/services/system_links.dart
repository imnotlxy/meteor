import 'package:flutter/services.dart';
import 'package:meteor/services/permalinks/matrix_link_router.dart';

/// Hands the links the system opens Meteor with (`matrix:` URIs, and
/// matrix.to where the platform routes it here) to [MatrixLinkRouter].
///
/// Each platform runner keeps the latest link that arrives before Dart
/// listens, such as the one the app was launched with, and returns it from
/// `listen`; later links are pushed with `open`. Whether the app is signed in
/// yet is the router's concern.
class SystemLinks {
  static const _platformChannel = MethodChannel('cc.lxy.meteor/system_links');

  final MatrixLinkRouter _router;
  final MethodChannel channel;

  SystemLinks(this._router, {this.channel = _platformChannel});

  Future<void> listen() async {
    channel.setMethodCallHandler(_handleCall);
    final String? launchUrl;
    try {
      launchUrl = await channel.invokeMethod<String>('listen');
    } on MissingPluginException {
      return;
    }
    if (launchUrl != null) {
      _router.openUrl(launchUrl);
    }
  }

  Future<void> _handleCall(MethodCall call) async {
    if (call.method == 'open' && call.arguments is String) {
      _router.openUrl(call.arguments as String);
    }
  }
}
