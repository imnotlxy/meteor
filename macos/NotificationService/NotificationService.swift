import UserNotifications

/// Turns hedwig's generic `event_id_only` alert into the actual message.
///
/// The push carries `room_id` / `event_id`; the Rust hub loaded by this
/// extension opens the session store shared through the App Group, fetches
/// and decrypts the event, and reports whether push rules allow showing it.
/// If anything fails, or the system ends the extension first, the gateway's
/// fallback content is delivered unchanged.
class NotificationService: UNNotificationServiceExtension {
  private let workQueue = DispatchQueue(label: "cc.lxy.meteor.nse", qos: .userInitiated)
  private var contentHandler: ((UNNotificationContent) -> Void)?
  private var bestAttemptContent: UNMutableNotificationContent?
  private var work: MeteorHub.Work?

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
      let dataDirectory = MeteorHub.dataDirectory()
    else {
      deliver(request.content)
      return
    }
    content.threadIdentifier = roomId
    let accountId = MeteorHub.accountId(in: request.content.userInfo)

    let work = MeteorHub.Work()
    self.work = work
    workQueue.async { [weak self] in
      func fetch(waitForKey: Bool) -> ResolvedNotification? {
        MeteorHub.fetchNotification(
          dataDirectory: dataDirectory,
          accountId: accountId,
          roomId: roomId,
          eventId: eventId,
          waitForKey: waitForKey,
          work: work
        )
      }
      let first = fetch(waitForKey: false)
      guard let first, first.awaitingKey else {
        DispatchQueue.main.async { self?.finish(with: first) }
        return
      }
      DispatchQueue.main.async { self?.showAsBestAttempt(first) }
      let readable = fetch(waitForKey: true)
      DispatchQueue.main.async {
        self?.finish(with: readable?.awaitingKey == false ? readable : first)
      }
    }
  }

  /// The system is about to take the extension away. What the hub has by now
  /// is in the best attempt, and it gives up all it holds on its own.
  override func serviceExtensionTimeWillExpire() {
    work?.cancel()
    if let content = bestAttemptContent {
      deliver(content)
    }
  }

  /// What shows if the key doesn't come before the system ends the extension.
  private func showAsBestAttempt(_ resolved: ResolvedNotification) {
    guard let content = bestAttemptContent, resolved.status == .event else {
      return
    }
    content.title = resolved.displayTitle
    content.body = resolved.displayBody
    if !resolved.isNoisy {
      content.sound = nil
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
}
