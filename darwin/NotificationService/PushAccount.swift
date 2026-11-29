import Foundation
import UserNotifications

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

enum EventNotifications {
  /// The notifications the system shows of [eventId] for [accountId]: a push
  /// names its event in `event_id`, a notification of the app in the target
  /// it carries as its `payload`. A push that names no account, or an
  /// [accountId] not known, goes by the event alone.
  static func identifiers(
    in delivered: [DeliveredPush],
    eventId: String,
    accountId: String?
  ) -> [String] {
    delivered
      .filter { push in
        let (event, account) = eventAndAccount(of: push.userInfo)
        guard event == eventId else {
          return false
        }
        guard let accountId, let account else {
          return true
        }
        return account == accountId
      }
      .map(\.identifier)
  }

  private static func eventAndAccount(of userInfo: [AnyHashable: Any]) -> (String?, String?) {
    if let event = userInfo["event_id"] as? String {
      return (event, PushAccount.id(in: userInfo))
    }
    guard
      let payload = (userInfo["payload"] as? String)?.data(using: .utf8),
      let target = try? JSONSerialization.jsonObject(with: payload) as? [String: Any]
    else {
      return (nil, nil)
    }
    return (target["eventId"] as? String, target["accountId"] as? String)
  }
}

/// How the app in front shows its notifications, which a push shown while it
/// is in front follows too: the app's own notifications are told of by the
/// same rules, and a push the extension marked is one the app does not tell
/// of again.
struct ForegroundRule {
  /// The user's setting to be notified while the app is in front.
  var notifies = true
  /// The room on screen, whose messages need no notification.
  var openRoomId: String?
  /// The account that runs, the only one the rule is about.
  var accountId: String?
}

enum ForegroundPushes {
  enum Presentation: Equatable {
    case alert
    /// Into the list, quietly: it takes the place of a notification of the
    /// same event.
    case quietly
    case not
  }

  /// `nil` for what is no push of a room, which the app's own notifications
  /// decide on.
  static func presentation(
    of userInfo: [AnyHashable: Any],
    isQuiet: Bool,
    rule: ForegroundRule
  ) -> Presentation? {
    guard let roomId = userInfo["room_id"] as? String else {
      return nil
    }
    if isQuiet {
      return .quietly
    }
    if let account = PushAccount.id(in: userInfo), let running = rule.accountId,
      account != running
    {
      return .alert
    }
    return rule.notifies && roomId != rule.openRoomId ? .alert : .not
  }
}

/// Decides how a push shows while the app is in front, and leaves every other
/// notification to the delegate it took the place of, which is how
/// `flutter_local_notifications` hears of its own.
final class ForegroundPushPresenter: NSObject, UNUserNotificationCenterDelegate {
  static let shared = ForegroundPushPresenter()

  var rule = ForegroundRule()
  private var next: UNUserNotificationCenterDelegate?

  /// Again whenever the rule changes, as a plugin may have set its own
  /// delegate since.
  func install() {
    let center = UNUserNotificationCenter.current()
    if center.delegate === self {
      return
    }
    next = center.delegate
    center.delegate = self
  }

  func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    let content = notification.request.content
    switch ForegroundPushes.presentation(
      of: content.userInfo,
      isQuiet: content.interruptionLevel == .passive,
      rule: rule
    ) {
    case .alert:
      completionHandler([.banner, .list, .sound, .badge])
    case .quietly:
      completionHandler([.list, .badge])
    case .not:
      completionHandler([])
    case nil:
      guard let next,
        next.responds(
          to: #selector(
            UNUserNotificationCenterDelegate.userNotificationCenter(_:willPresent:withCompletionHandler:)))
      else {
        completionHandler([])
        return
      }
      next.userNotificationCenter?(
        center, willPresent: notification, withCompletionHandler: completionHandler)
    }
  }

  func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    guard let next,
      next.responds(
        to: #selector(
          UNUserNotificationCenterDelegate.userNotificationCenter(_:didReceive:withCompletionHandler:)))
    else {
      completionHandler()
      return
    }
    next.userNotificationCenter?(center, didReceive: response, withCompletionHandler: completionHandler)
  }

  func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    openSettingsFor notification: UNNotification?
  ) {
    next?.userNotificationCenter?(center, openSettingsFor: notification)
  }
}
