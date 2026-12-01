import 'dart:async';

import 'package:meteor/models/desktop_notification.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor_unifiedpush/meteor_unifiedpush.dart';

/// UnifiedPush on Linux, after its D-Bus specification, which Rust speaks
/// (`native/meteor-dbus/src/unifiedpush`): it owns the app's name on the
/// session bus while the app uses UnifiedPush, registers with distributors
/// and keeps the registration in `unifiedpush.json`, which the helper
/// `meteor-unifiedpush` shares while the app does not run.
///
/// A distributor that is neither on the bus nor startable by it is waited for
/// rather than taken for removed; when it is back, the app hears of it
/// through [UnifiedPushDistributorBack].
class LinuxUnifiedPushConnector implements UnifiedPushConnector {
  LinuxUnifiedPushConnector({
    required this._dataDir,
    this._desktop = Hub,
    Stream<UnifiedPushNewsEvent>? news,
  }) : _news = news ?? HubEvents.unifiedPush;

  final String _dataDir;

  /// The account in front's commands, which the desktop's are among.
  final AccountCommands _desktop;
  final Stream<UnifiedPushNewsEvent> _news;

  @override
  late final Stream<UnifiedPushEvent> events = _news.map(_eventOf);

  static UnifiedPushEvent _eventOf(UnifiedPushNewsEvent event) =>
      switch (event.news) {
        UnifiedPushNews.newEndpoint => UnifiedPushNewEndpoint(event.endpoint!),
        UnifiedPushNews.unregistered => const UnifiedPushUnregistered(),
        UnifiedPushNews.registrationFailed => UnifiedPushRegistrationFailed(
          event.reason,
        ),
        UnifiedPushNews.distributorBack => const UnifiedPushDistributorBack(),
      };

  @override
  Future<List<UnifiedPushDistributor>> distributors() async {
    final listed = await _guarded(
      () => _desktop.unifiedPushDistributors(_dataDir),
    );
    if (!listed.available) {
      throw const UnifiedPushUnavailable('no session bus');
    }
    return [
      for (final distributor in listed.distributors)
        UnifiedPushDistributor(id: distributor.id, name: distributor.name),
    ];
  }

  @override
  Future<String?> distributor() async => (await _registration()).distributor;

  @override
  Future<bool> registrationEnded() async => (await _registration()).ended;

  @override
  Future<String?> endpoint() async => (await _registration()).endpoint;

  /// Read again on every call: the helper may have written it since.
  Future<UnifiedPushRegistration> _registration() =>
      _guarded(() => _desktop.unifiedPushRegistration(_dataDir));

  @override
  Future<void> register(String distributor) async {
    final reached = await _guarded(
      () => _desktop.unifiedPushRegister(_dataDir, distributor),
    );
    if (!reached.available) {
      throw const UnifiedPushUnavailable('no session bus');
    }
  }

  @override
  Future<void> unregister() async {
    final reached = await _guarded(
      () => _desktop.unifiedPushUnregister(_dataDir),
    );
    if (!reached.available) {
      throw const UnifiedPushUnavailable('no session bus');
    }
  }

  @override
  Future<void> close() => _guarded(_desktop.unifiedPushClose);

  /// A hub that can't run the command is a desktop that can't be reached.
  static Future<T> _guarded<T>(Future<T> Function() call) async {
    try {
      return await call();
    } on HubException catch (error) {
      throw UnifiedPushUnavailable(error);
    }
  }
}
