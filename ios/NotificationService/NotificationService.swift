import Intents
import UserNotifications

/// Turns hedwig's generic `event_id_only` alert into the actual message.
///
/// The push carries `room_id` / `event_id`; the Rust hub loaded by this
/// extension opens the session store shared through the App Group, fetches
/// and decrypts the event, and reports whether push rules allow showing it.
/// If anything fails, or the system ends the extension first, the gateway's
/// fallback content is delivered unchanged. An event the app or an earlier
/// delivery of the same push told of already takes the place of that
/// notification quietly.
///
/// When the room avatar is available the alert is promoted to a Communication
/// Notification (`INSendMessageIntent`) so iOS renders the avatar in place of
/// the app icon.
class NotificationService: UNNotificationServiceExtension {
  private let workQueue = DispatchQueue(label: "cc.lxy.meteor.nse", qos: .userInitiated)
  private var contentHandler: ((UNNotificationContent) -> Void)?
  private var bestAttemptContent: UNMutableNotificationContent?
  private var work: MeteorHub.Work?
  private var toldOf: (() -> Bool?)?
  private var told: Bool?
  private var pushedEvent: (eventId: String, accountId: String?)?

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
    let accountId = PushAccount.id(in: request.content.userInfo)
    pushedEvent = (eventId, accountId)
    toldOf = {
      MeteorHub.markTold(
        dataDirectory: dataDirectory,
        accountId: accountId,
        roomId: roomId,
        eventId: eventId
      )
    }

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
        DispatchQueue.main.async { self?.hubReturned(with: first) }
        return
      }
      DispatchQueue.main.async { self?.showAsBestAttempt(first) }
      let readable = fetch(waitForKey: true)
      DispatchQueue.main.async {
        self?.hubReturned(with: readable?.awaitingKey == false ? readable : first)
      }
    }
  }

  /// The system is about to take the extension away. A hub still at work
  /// gives up all it holds and returns with what it has, which then is
  /// delivered: it returns at once, unless the answer to a refresh token is
  /// still on its way. That answer is what this waits for, as servers that
  /// take a refresh token only once, like continuwuity, turn the token down
  /// when the app tries it again, and the account is signed out. Should the
  /// system end the extension first, it shows the push as it came.
  override func serviceExtensionTimeWillExpire() {
    if let work {
      work.cancel()
      return
    }
    if let content = bestAttemptContent {
      deliverOnce(content)
    }
  }

  private func hubReturned(with resolved: ResolvedNotification?) {
    work = nil
    finish(with: resolved)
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
      deliverOnce(content)
      return
    }

    switch resolved.status {
    case .event:
      content.title = resolved.displayTitle
      content.body = resolved.displayBody
      if !resolved.isNoisy {
        content.sound = nil
      }
      guard isFirstToTell() else {
        deliverInPlaceOfEarlier(readable: resolved.awaitingKey ? nil : content)
        return
      }
      guard let avatar = resolved.roomAvatarImage else {
        deliver(content)
        return
      }
      Task { @MainActor [weak self] in
        let communication = await Self.communicationContent(
          from: content,
          resolved: resolved,
          avatar: avatar
        )
        self?.deliver(communication ?? content)
      }
    case .filteredOut, .redacted:
      deliverNothing()
    case .notFound, .failed:
      deliverOnce(content)
    }
  }

  /// Whether nothing told of the event yet, which from now on is this.
  /// One that can't be marked is told of, as before there were marks. Asked
  /// once: what this marked is its own to tell of on every path after.
  private func isFirstToTell() -> Bool {
    if let told {
      return told
    }
    let first = toldOf?() ?? true
    told = first
    return first
  }

  private func deliverOnce(_ content: UNNotificationContent) {
    if isFirstToTell() {
      deliver(content)
    } else {
      deliverInPlaceOfEarlier(readable: nil)
    }
  }

  /// The app or this push delivered before told of the event already. Without
  /// the filtering entitlement the system may show whatever is handed back,
  /// so this takes the place of the earlier notification instead, quietly:
  /// with the words [readable] has of it, else with the earlier one's.
  private func deliverInPlaceOfEarlier(readable: UNNotificationContent?) {
    guard let pushedEvent, let pushed = bestAttemptContent else {
      deliverNothing()
      return
    }
    let center = UNUserNotificationCenter.current()
    center.getDeliveredNotifications { delivered in
      let earlier = EventNotifications.identifiers(
        in: delivered.map {
          DeliveredPush(
            identifier: $0.request.identifier,
            threadIdentifier: $0.request.content.threadIdentifier,
            userInfo: $0.request.content.userInfo
          )
        },
        eventId: pushedEvent.eventId,
        accountId: pushedEvent.accountId
      )
      let earlierContent = delivered.last { earlier.contains($0.request.identifier) }?.request.content
      let quiet = UNMutableNotificationContent()
      let shown = readable ?? earlierContent ?? pushed
      quiet.title = shown.title
      quiet.subtitle = shown.subtitle
      quiet.body = shown.body
      quiet.threadIdentifier = pushed.threadIdentifier
      quiet.userInfo = pushed.userInfo
      quiet.badge = pushed.badge
      quiet.interruptionLevel = .passive
      center.removeDeliveredNotifications(withIdentifiers: earlier)
      DispatchQueue.main.async { [weak self] in
        self?.deliver(quiet)
      }
    }
  }

  /// Empty content is not displayed by the system; it keeps the badge the
  /// gateway computed so the unread count still updates.
  private func deliverNothing() {
    let silent = UNMutableNotificationContent()
    silent.badge = bestAttemptContent?.badge
    deliver(silent)
  }

  private func deliver(_ content: UNNotificationContent) {
    guard let handler = contentHandler else {
      return
    }
    contentHandler = nil
    handler(content)
  }

  /// Rebuilds `content` as a Communication Notification. iOS derives the title
  /// from the sender and, for group rooms, the subtitle from the group name,
  /// so the body carries only the message itself.
  private static func communicationContent(
    from content: UNMutableNotificationContent,
    resolved: ResolvedNotification,
    avatar: INImage
  ) async -> UNNotificationContent? {
    let senderId = resolved.senderId ?? resolved.roomId
    let sender = INPerson(
      personHandle: INPersonHandle(value: senderId, type: .unknown),
      nameComponents: nil,
      displayName: resolved.displaySender,
      image: resolved.isDirect ? avatar : nil,
      contactIdentifier: nil,
      customIdentifier: senderId
    )

    var speakableGroupName: INSpeakableString?
    var recipients: [INPerson]?
    if !resolved.isDirect {
      speakableGroupName = INSpeakableString(spokenPhrase: resolved.displayTitle)
      let me = INPerson(
        personHandle: INPersonHandle(value: resolved.roomId, type: .unknown),
        nameComponents: nil,
        displayName: nil,
        image: nil,
        contactIdentifier: nil,
        customIdentifier: nil,
        isMe: true
      )
      recipients = [sender, me]
    }

    let intent = INSendMessageIntent(
      recipients: recipients,
      outgoingMessageType: .outgoingMessageText,
      content: nil,
      speakableGroupName: speakableGroupName,
      conversationIdentifier: resolved.roomId,
      serviceName: nil,
      sender: sender,
      attachments: nil
    )
    if speakableGroupName != nil {
      intent.setImage(avatar, forParameterNamed: \.speakableGroupName)
    }

    let interaction = INInteraction(intent: intent, response: nil)
    interaction.direction = .incoming
    try? await interaction.donate()

    content.body = resolved.messagePreview
    return try? content.updating(from: intent)
  }
}

extension ResolvedNotification {
  /// Thumbnail cached by the Rust hub in the shared App Group container.
  var roomAvatarImage: INImage? {
    guard
      let roomAvatarPath,
      let data = try? Data(contentsOf: URL(fileURLWithPath: roomAvatarPath)),
      !data.isEmpty
    else {
      return nil
    }
    return INImage(imageData: data)
  }
}
