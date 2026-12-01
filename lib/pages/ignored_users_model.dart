import 'dart:async';

import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/page_model.dart';

/// What the ignored users page tells the user of an unblocking.
enum IgnoredUsersReport { unblocked, unblockFailed }

/// The account's ignored users, kept current by the changes Rust reports,
/// e.g. from another device, and the unblocking of each.
class IgnoredUsersModel extends PageModel<IgnoredUsersReport> {
  IgnoredUsersModel(this._hub, AccountEventStreams events) {
    follow(
      events.ignoredUsers,
      (userIds) => this.userIds.take(_sorted(userIds)),
    );
    unawaited(userIds.load());
  }

  final AccountCommands _hub;

  /// In the order of their IDs.
  late final Loaded<List<String>> userIds = loaded(
    () async => _sorted(await _hub.ignoredUsers()),
  );

  /// The users being unblocked.
  late final PendingChanges<String> unblocking = pendingChanges();

  Future<void> unblock(String userId) async {
    final outcome = await unblocking.run(
      userId,
      () => _hub.setUserIgnored(userId, false),
    );
    if (outcome.wasDropped) {
      return;
    }
    if (outcome.error case final error?) {
      report(IgnoredUsersReport.unblockFailed, error);
      return;
    }
    // Shown at once; Rust's change of the list follows. A list that was
    // asked for before the user was unblocked no longer counts.
    userIds.take([
      for (final candidate in userIds.value ?? const <String>[])
        if (candidate != userId) candidate,
    ]);
    report(IgnoredUsersReport.unblocked);
  }

  static List<String> _sorted(List<String> userIds) =>
      List<String>.of(userIds)..sort();
}
