import 'package:meteor/models/generated/share.g.dart';

export 'package:meteor/models/generated/share.g.dart'
    show ShareProgress, ShareRooms, ShareRoomsState;

/// What the user interface asks of a [ShareRooms].
extension ShareRoomsReading on ShareRooms {
  /// `false` while nothing is stored of the account's rooms yet, so that
  /// [rooms] being empty says nothing: the list comes with refreshing it.
  bool get isStored => state == ShareRoomsState.stored;
}

/// What the user interface asks of a [ShareProgress].
extension ShareProgressReading on ShareProgress {
  /// The part that is done, `null` before anything is known of it.
  double? get fraction {
    if (messages == 0) return null;
    final total = totalBytes;
    final ofFile = total == null || total == 0
        ? 0.0
        : (transferredBytes / total).clamp(0.0, 1.0);
    return ((sent + ofFile) / messages).clamp(0.0, 1.0);
  }
}
