import Cocoa
import UserNotifications

// What the app does on its own for a call ringing, apart from Flutter so that
// `macos/checks` can run it: the Dock icon asking for attention, the
// notification category with the call's buttons, and finding the pushes of a
// call that the notification service extension showed.

/// What asking for the user's attention takes of `NSApplication`.
protocol AttentionRequesting: AnyObject {
  var isActive: Bool { get }
  func requestUserAttention(_ requestType: NSApplication.RequestUserAttentionType) -> Int
  func cancelUserAttentionRequest(_ request: Int)
}

extension NSApplication: AttentionRequesting {}

/// The Dock icon bouncing while a call rings and the app is not in front.
///
/// A critical request bounces until it is cancelled or the app is activated,
/// so it can be taken back once the call stops ringing. Bringing the window
/// forward could not be, and takes the keyboard from whatever the user is
/// typing into, which apps on the Mac leave to the user.
final class CallAttention {
  private let application: AttentionRequesting
  private var pendingRequest: Int?

  init(application: AttentionRequesting) {
    self.application = application
  }

  func request() {
    guard pendingRequest == nil, !application.isActive else {
      return
    }
    pendingRequest = application.requestUserAttention(.criticalRequest)
  }

  func clear() {
    if let pendingRequest {
      application.cancelUserAttentionRequest(pendingRequest)
    }
    pendingRequest = nil
  }

  /// The system ends the request itself once the app is activated, after
  /// which another call may ask anew.
  func applicationDidBecomeActive() {
    pendingRequest = nil
  }
}

/// The category of the notifications of ringing calls, with the buttons to
/// answer and to decline. `lib/services/darwin_call_notifications.dart`
/// names the same identifiers.
enum CallNotificationCategory {
  static let identifier = "meteor.incoming_call"
  static let answerAction = "call.answer"
  static let declineAction = "call.decline"

  static func make(answer: String, decline: String) -> UNNotificationCategory {
    UNNotificationCategory(
      identifier: identifier,
      actions: [
        // Answering goes on in the app's window, which the system brings up.
        UNNotificationAction(identifier: answerAction, title: answer, options: [.foreground]),
        UNNotificationAction(identifier: declineAction, title: decline, options: [.destructive]),
      ],
      intentIdentifiers: [],
      options: []
    )
  }

  /// The center keeps one set of categories for the whole app, which other
  /// categories may be part of.
  static func replacing(
    in categories: Set<UNNotificationCategory>,
    with category: UNNotificationCategory
  ) -> Set<UNNotificationCategory> {
    categories.filter { $0.identifier != category.identifier }.union([category])
  }
}

/// A delivered notification, as far as finding the pushes of an event goes.
struct DeliveredNotification {
  let identifier: String
  let userInfo: [AnyHashable: Any]
}

enum EventPushes {
  /// The pushes the gateway sent for [eventId], which name it in `event_id`.
  static func identifiers(in delivered: [DeliveredNotification], eventId: String) -> [String] {
    delivered
      .filter { $0.userInfo["event_id"] as? String == eventId }
      .map(\.identifier)
  }
}
