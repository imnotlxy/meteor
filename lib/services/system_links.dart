import 'package:flutter/services.dart';
import 'package:meteor/services/permalinks/matrix_link.dart';
import 'package:meteor/services/permalinks/matrix_link_router.dart';

/// Hands the links the system opens Meteor with (`matrix:` URIs, and
/// matrix.to where the platform routes it here) to [MatrixLinkRouter].
///
/// Each platform runner keeps the latest link that arrives before Dart
/// listens, such as the one the app was launched with, and returns it from
/// `listen`; later links are pushed with `open`. Whether the app is signed in
/// yet is the router's concern.
///
/// After each link, and whenever that changes, the runner is told with `kept`
/// which link from the system the router still keeps unopened, e.g. until the
/// user signs in, or `null` once it is opened or dropped. A runner whose app can be torn down and
/// restored in the meantime, like an Android activity, saves that URL and
/// returns it from `listen` again; runners without `kept` ignore it.
class SystemLinks {
  static const _platformChannel = MethodChannel('cc.lxy.meteor/system_links');

  final MatrixLinkRouter _router;
  final MethodChannel channel;

  ({MatrixLink link, String url})? _kept;
  bool _runnerTakesKept = true;

  SystemLinks(this._router, {this.channel = _platformChannel});

  Future<void> listen() async {
    channel.setMethodCallHandler(_handleCall);
    final String? launchUrl;
    try {
      launchUrl = await channel.invokeMethod<String>('listen');
    } on MissingPluginException {
      return;
    }
    _router.pendingLink.addListener(_pendingLinkChanged);
    if (launchUrl != null) {
      _open(launchUrl);
    }
  }

  Future<void> _handleCall(MethodCall call) async {
    if (call.method == 'open' && call.arguments is String) {
      _open(call.arguments as String);
    }
  }

  // The runner counts every link it hands over as kept until told otherwise,
  // so each one gets an answer, even one that opened at once or was no
  // Matrix link at all.
  void _open(String url) {
    final pending = _router.openUrl(url) ? _router.pendingLink.value : null;
    if (pending != null) {
      _kept = (link: pending, url: url);
    }
    _reportKept();
  }

  void _pendingLinkChanged() {
    final kept = _kept;
    if (kept != null && _router.pendingLink.value != kept.link) {
      _kept = null;
      _reportKept();
    }
  }

  Future<void> _reportKept() async {
    if (!_runnerTakesKept) {
      return;
    }
    try {
      await channel.invokeMethod<void>('kept', _kept?.url);
    } on MissingPluginException {
      _runnerTakesKept = false;
    }
  }
}
