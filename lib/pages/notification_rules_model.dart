import 'dart:async';

import 'package:meteor/models/notification_defaults.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/page_model.dart';

/// The account's default notification rules, kept current by the changes
/// Rust reports, e.g. from another device, and the switching of each.
///
/// What was loaded does not replace a change that came first, which is at
/// least as new. One switch is saved at a time, and why the last save
/// failed stays until the next one or until [forgetSaveFailure].
class NotificationRulesModel extends PageModel<Never> {
  NotificationRulesModel(this._hub, AccountEventStreams events) {
    follow(events.notificationDefaults, defaults.take);
    unawaited(defaults.load());
  }

  final AccountCommands _hub;

  late final Loaded<NotificationDefaults> defaults = loaded(
    _hub.notificationDefaults,
  );

  /// The switch being saved.
  late final PendingChanges<NotificationSwitch> saving = pendingChanges();

  /// Whether there is nothing to show because the rules could not be read.
  bool get loadFailed => !defaults.hasValue && defaults.error != null;

  HubException? get saveFailure => _saveFailure;
  HubException? _saveFailure;

  Future<void> setSwitch(NotificationSwitch rule, bool enabled) async {
    if (saving.isNotEmpty) {
      return;
    }
    _saveFailure = null;
    final outcome = await saving.run(
      rule,
      () => _hub.setNotificationSwitch(rule, enabled),
    );
    if (outcome.error case final error?) {
      update(() => _saveFailure = error);
    }
  }

  void forgetSaveFailure() => update(() => _saveFailure = null);
}
