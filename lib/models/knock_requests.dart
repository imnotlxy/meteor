import 'package:meteor/models/generated/knocks.g.dart';

export 'package:meteor/models/generated/discover.g.dart' show KnockOutcome;
export 'package:meteor/models/generated/knocks.g.dart'
    show KnockRequest, KnockRequests, OwnMembershipChange;

/// What the user interface asks of a [KnockRequest].
extension KnockRequestReading on KnockRequest {
  String get name => displayName ?? userId;

  bool get canAnswer => canAccept || canDecline || canBan;
}

/// What the user interface asks of a [KnockRequests].
extension KnockRequestsReading on KnockRequests {
  List<KnockRequest> get answerable =>
      requests.where((request) => request.canAnswer).toList();

  /// What the banner announces: requests not dismissed or looked at yet.
  List<KnockRequest> get unseenAnswerable =>
      answerable.where((request) => !request.isSeen).toList();
}
