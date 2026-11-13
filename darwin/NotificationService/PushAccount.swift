import Foundation

/// The account a push is for, shared by the notification service extension,
/// which reads the message with it, and the app, which clears the pushes of
/// a room once that account has read it.
enum PushAccount {
  private static let key = "meteor_account"

  /// The account a push names: at the top level when the gateway merged the
  /// pusher's `default_payload` into it (Sygnal), otherwise in the pusher data
  /// it passes on as JSON in `devices` (hedwig). Mirrors
  /// `PushMessage.fromData` in Dart.
  static func id(in userInfo: [AnyHashable: Any]) -> String? {
    if let account = userInfo[key] as? String, !account.isEmpty {
      return account
    }
    guard
      let devices = (userInfo["devices"] as? String)?.data(using: .utf8),
      let decoded = try? JSONSerialization.jsonObject(with: devices) as? [[String: Any]],
      let data = decoded.first?["data"] as? [String: Any],
      let payload = data["default_payload"] as? [String: Any],
      let account = payload[key] as? String,
      !account.isEmpty
    else {
      return nil
    }
    return account
  }
}

/// A push the system shows, as far as finding the pushes of a room goes.
struct DeliveredPush {
  let identifier: String
  let threadIdentifier: String
  let userInfo: [AnyHashable: Any]
}

enum RoomPushes {
  /// The pushes of [roomId] that [accountId] has read: the extension groups a
  /// push by its room in `threadIdentifier`, and a push it did not get to
  /// still carries the gateway's `room_id`. Another account in the same room
  /// keeps its pushes. A push that names no account, or an [accountId] not
  /// known, goes by the room alone.
  static func identifiers(
    in delivered: [DeliveredPush],
    roomId: String,
    accountId: String?
  ) -> [String] {
    delivered
      .filter { push in
        guard push.threadIdentifier == roomId || push.userInfo["room_id"] as? String == roomId
        else {
          return false
        }
        guard let accountId, let pushAccount = PushAccount.id(in: push.userInfo) else {
          return true
        }
        return pushAccount == accountId
      }
      .map(\.identifier)
  }
}
