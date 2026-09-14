import UserNotifications

/// Turns hedwig's generic `event_id_only` alert into the actual message.
///
/// The push carries `room_id` / `event_id`; the Rust hub linked into this
/// extension opens the session store shared through the App Group, fetches
/// and decrypts the event, and reports whether push rules allow showing it.
/// If anything fails within the time budget the gateway's fallback content is
/// delivered unchanged.
class NotificationService: UNNotificationServiceExtension {
  private static let appGroupIdentifier = "group.cc.lxy.meteor"
  private static let dataDirectoryName = "meteor"

  private let workQueue = DispatchQueue(label: "cc.lxy.meteor.nse", qos: .userInitiated)
  private var contentHandler: ((UNNotificationContent) -> Void)?
  private var bestAttemptContent: UNMutableNotificationContent?

  override func didReceive(
    _ request: UNNotificationRequest,
    withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
  ) {
    self.contentHandler = contentHandler
    let content = request.content.mutableCopy() as? UNMutableNotificationContent
    bestAttemptContent = content

    guard
      let content,
      let roomId = request.content.userInfo["room_id"] as? String,
      let eventId = request.content.userInfo["event_id"] as? String,
      let dataDirectory = Self.dataDirectory()
    else {
      deliver(request.content)
      return
    }
    content.threadIdentifier = roomId

    workQueue.async { [weak self] in
      let resolved = MeteorHub.fetchNotification(
        dataDirectory: dataDirectory,
        roomId: roomId,
        eventId: eventId
      )
      DispatchQueue.main.async {
        self?.finish(with: resolved)
      }
    }
  }

  override func serviceExtensionTimeWillExpire() {
    if let content = bestAttemptContent {
      deliver(content)
    }
  }

  private func finish(with resolved: ResolvedNotification?) {
    guard let content = bestAttemptContent else {
      return
    }
    guard let resolved else {
      deliver(content)
      return
    }

    switch resolved.status {
    case .event:
      content.title = resolved.displayTitle
      content.body = resolved.displayBody
      if !resolved.isNoisy {
        content.sound = nil
      }
      deliver(content)
    case .filteredOut, .redacted:
      // Empty content is not displayed by the system; keep the badge the
      // gateway computed so the unread count still updates.
      let silent = UNMutableNotificationContent()
      silent.badge = content.badge
      deliver(silent)
    case .notFound, .failed:
      deliver(content)
    }
  }

  private func deliver(_ content: UNNotificationContent) {
    guard let handler = contentHandler else {
      return
    }
    contentHandler = nil
    handler(content)
  }

  private static func dataDirectory() -> String? {
    FileManager.default
      .containerURL(forSecurityApplicationGroupIdentifier: appGroupIdentifier)?
      .appendingPathComponent(dataDirectoryName)
      .path
  }
}

/// Decoded `PushNotificationData` from `native/hub/src/dto/push.rs`.
struct ResolvedNotification: Decodable {
  enum Status: String, Decodable {
    case event
    case notFound
    case filteredOut
    case redacted
    case failed
  }

  let status: Status
  let roomName: String?
  let senderId: String?
  let senderName: String?
  let body: String?
  let isDirect: Bool
  let isMention: Bool
  let isNoisy: Bool

  var displayTitle: String {
    let name = roomName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return name.isEmpty ? "Meteor" : name
  }

  /// Mirrors `PushNotificationContent.displayBody` in Dart: the sender is
  /// prefixed in group rooms and omitted in direct chats.
  var displayBody: String {
    let trimmedBody = body?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let preview = trimmedBody.isEmpty ? "New message" : trimmedBody
    let sender = (senderName ?? senderId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let withSender: String
    if isDirect || sender.isEmpty || sender == displayTitle {
      withSender = preview
    } else {
      withSender = "\(sender): \(preview)"
    }
    return isMention ? "@ \(withSender)" : withSender
  }
}

enum MeteorHub {
  static func fetchNotification(
    dataDirectory: String,
    roomId: String,
    eventId: String
  ) -> ResolvedNotification? {
    guard let raw = meteor_fetch_notification(dataDirectory, roomId, eventId) else {
      return nil
    }
    defer { meteor_string_free(raw) }
    let json = Data(String(cString: raw).utf8)
    return try? JSONDecoder().decode(ResolvedNotification.self, from: json)
  }
}
