import 'dart:async';

import 'package:meteor/models/knock_requests.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/page_model.dart';

/// How a request was answered.
enum KnockAnswer { accept, decline, ban }

/// Where [KnockRequestsController] reads and answers a room's requests;
/// widget tests replace it to run without Rust.
class KnockRequestsSource {
  final Future<KnockRequests> Function(String roomId) load;
  final Stream<KnockRequests> Function() updates;
  final Future<void> Function(String roomId, String userId) accept;
  final Future<void> Function(
    String roomId,
    String userId, {
    String? reason,
    bool ban,
  })
  decline;
  final Future<void> Function(String roomId, List<String> userIds) markSeen;

  const KnockRequestsSource({
    required this.load,
    required this.updates,
    required this.accept,
    required this.decline,
    required this.markSeen,
  });

  /// The requests of [account].
  KnockRequestsSource.of(AccountHub account)
    : this(
        load: account.knockRequests,
        updates: () => account.events.knockRequests,
        accept: account.acceptKnockRequest,
        decline: account.declineKnockRequest,
        markSeen: account.markKnockRequestsSeen,
      );
}

/// The pending requests to join one room, kept current by Rust's knock
/// request updates, together with the progress of the user's answers.
///
/// An answered request stays hidden until the update that drops it arrives,
/// so a slow sync cannot offer it again; a new knock by the same user is a
/// new request and shows up anew.
class KnockRequestsController extends PageModel<Never> {
  final String roomId;
  final KnockRequestsSource source;
  final Set<String> _answeredEventIds = {};

  /// Marked as seen here, until Rust's update confirms it.
  final Set<String> _seenEventIds = {};
  final Map<String, (KnockAnswer, HubException)> _failures = {};

  /// A failed load leaves the list empty, which shows up with the next
  /// update; one that answers after an update no longer counts.
  late final Loaded<KnockRequests> _loaded = loaded(
    () => source.load(roomId),
    onLoaded: _forgetAllBut,
  );

  /// The requests being answered, by event ID.
  late final PendingChanges<String> _busy = pendingChanges();

  KnockRequestsController(this.roomId, {required this.source}) {
    follow(source.updates().where((update) => update.roomId == roomId), (
      update,
    ) {
      _forgetAllBut(update);
      _loaded.take(update);
    });
    unawaited(_loaded.load());
  }

  KnockRequests get _requests => _loaded.value ?? KnockRequests(roomId: roomId);

  /// Drops what was kept of requests that are no longer pending.
  void _forgetAllBut(KnockRequests update) {
    final pending = {for (final request in update.requests) request.eventId};
    _answeredEventIds.retainAll(pending);
    _seenEventIds.retainAll(pending);
    _failures.removeWhere((eventId, _) => !pending.contains(eventId));
  }

  /// The requests the user may answer, newest first.
  List<KnockRequest> get requests => _requests.answerable
      .where((request) => !_answeredEventIds.contains(request.eventId))
      .toList();

  List<KnockRequest> get unseen => requests
      .where(
        (request) =>
            !request.isSeen && !_seenEventIds.contains(request.eventId),
      )
      .toList();

  bool isBusy(KnockRequest request) => _busy.contains(request.eventId);

  (KnockAnswer, HubException)? failureOf(KnockRequest request) =>
      _failures[request.eventId];

  /// Returns the failure, if any; it is also kept for [failureOf], unless it
  /// is the end of the session, which is no failure to show.
  Future<HubException?> answer(
    KnockRequest request,
    KnockAnswer answer, {
    String? reason,
  }) async {
    final eventId = request.eventId;
    if (isBusy(request)) {
      return null;
    }
    _failures.remove(eventId);
    final outcome = await _busy.run(
      eventId,
      () => switch (answer) {
        KnockAnswer.accept => source.accept(roomId, request.userId),
        KnockAnswer.decline => source.decline(
          roomId,
          request.userId,
          reason: reason,
        ),
        KnockAnswer.ban => source.decline(
          roomId,
          request.userId,
          reason: reason,
          ban: true,
        ),
      },
    );
    if (outcome.wasDropped) {
      return null;
    }
    final error = outcome.error;
    update(() {
      if (error == null) {
        _answeredEventIds.add(eventId);
      } else {
        _failures[eventId] = (answer, error);
      }
    });
    return error;
  }

  /// Marks the requests as seen, so the room's banner no longer announces
  /// them. Seen state lives in the account's store, which confirms it with the
  /// next update.
  Future<void> markSeen(List<KnockRequest> requests) async {
    final newlySeen = [
      for (final request in requests)
        if (!request.isSeen && _seenEventIds.add(request.eventId)) request,
    ];
    if (newlySeen.isEmpty) {
      return;
    }
    update(() {});
    final userIds = [for (final request in newlySeen) request.userId];
    try {
      await source.markSeen(roomId, userIds);
    } on HubException {
      // Forgetting the optimistic marks lets the next update show the banner
      // again and try once more. Notifying right away would make the list
      // page, which marks whatever it shows, retry in a loop.
      _seenEventIds.removeAll([
        for (final request in newlySeen) request.eventId,
      ]);
    }
  }
}
