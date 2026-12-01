import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/models/knock_requests.dart';
import 'package:meteor/services/native/hub.dart';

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

  static final KnockRequestsSource hub = KnockRequestsSource(
    load: Hub.knockRequests,
    updates: () => HubEvents.knockRequests,
    accept: Hub.acceptKnockRequest,
    decline: Hub.declineKnockRequest,
    markSeen: Hub.markKnockRequestsSeen,
  );
}

/// The pending requests to join one room, kept current by Rust's knock
/// request updates, together with the progress of the user's answers.
///
/// An answered request stays hidden until the update that drops it arrives,
/// so a slow sync cannot offer it again; a new knock by the same user is a
/// new request and shows up anew.
class KnockRequestsController extends ChangeNotifier {
  final String roomId;
  final KnockRequestsSource source;
  late final StreamSubscription<KnockRequests> _subscription;
  KnockRequests _requests;
  bool _hasUpdate = false;
  bool _isDisposed = false;
  final Set<String> _answeredEventIds = {};

  /// Marked as seen here, until Rust's update confirms it.
  final Set<String> _seenEventIds = {};
  final Set<String> _busyEventIds = {};
  final Map<String, (KnockAnswer, HubException)> _failures = {};

  KnockRequestsController(this.roomId, {KnockRequestsSource? source})
    : source = source ?? KnockRequestsSource.hub,
      _requests = KnockRequests(roomId: roomId) {
    _subscription = this.source
        .updates()
        .where((update) => update.roomId == roomId)
        .listen((update) {
          _hasUpdate = true;
          _apply(update);
        });
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      final current = await source.load(roomId);
      if (!_isDisposed && !_hasUpdate) {
        _apply(current);
      }
    } on HubException {
      // The list shows up with the next update.
    }
  }

  void _apply(KnockRequests update) {
    if (_isDisposed) {
      return;
    }
    final pending = {for (final request in update.requests) request.eventId};
    _answeredEventIds.retainAll(pending);
    _seenEventIds.retainAll(pending);
    _failures.removeWhere((eventId, _) => !pending.contains(eventId));
    _requests = update;
    notifyListeners();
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

  bool isBusy(KnockRequest request) => _busyEventIds.contains(request.eventId);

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
    if (_busyEventIds.contains(eventId)) {
      return null;
    }
    _busyEventIds.add(eventId);
    _failures.remove(eventId);
    notifyListeners();
    HubException? error;
    try {
      await switch (answer) {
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
      };
    } on HubException catch (exception) {
      error = exception;
    }
    if (_isDisposed) {
      return error;
    }
    _busyEventIds.remove(eventId);
    if (error == null) {
      _answeredEventIds.add(eventId);
    } else if (error.code != HubErrorCode.sessionEnded) {
      _failures[eventId] = (answer, error);
    }
    notifyListeners();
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
    notifyListeners();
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

  @override
  void dispose() {
    _isDisposed = true;
    unawaited(_subscription.cancel());
    super.dispose();
  }
}
