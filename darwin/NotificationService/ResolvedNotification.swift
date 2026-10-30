import Foundation

/// Decoded `PushNotificationData` from `native/hub/src/dto/push.rs`, shared by
/// the iOS and macOS Notification Service Extensions.
///
/// The coding keys are spelled out because
/// `test/services/push/notification_service_contract_test.dart` checks them
/// against `native/hub/src/dto/fixtures/push_notification_data.json`, the
/// golden JSON the Rust DTO is serialized against.
struct ResolvedNotification: Decodable {
  enum Status: String, Decodable {
    case event = "event"
    case notFound = "notFound"
    case filteredOut = "filteredOut"
    case redacted = "redacted"
    case failed = "failed"
  }

  enum CodingKeys: String, CodingKey {
    case status = "status"
    case roomId = "roomId"
    case roomName = "roomName"
    case roomAvatarPath = "roomAvatarPath"
    case isDirect = "isDirect"
    case senderId = "senderId"
    case senderName = "senderName"
    case preview = "preview"
    case isMention = "isMention"
    case isNoisy = "isNoisy"
  }

  let status: Status
  let roomId: String
  let roomName: String?
  let roomAvatarPath: String?
  let isDirect: Bool
  let senderId: String?
  let senderName: String?
  let preview: NotificationPreview?
  let isMention: Bool
  let isNoisy: Bool

  var displayTitle: String {
    let name = trimmedRoomName
    return name.isEmpty ? "Meteor" : name
  }

  var displaySender: String {
    let sender = trimmedSender
    return sender.isEmpty ? displayTitle : sender
  }

  /// The message itself, without any sender attribution.
  var messagePreview: String {
    isMention ? "@ \(previewText)" : previewText
  }

  /// Mirrors `PushNotificationContent.displayBody` in Dart: the sender is
  /// prefixed in group rooms and omitted in direct chats.
  var displayBody: String {
    let sender = trimmedSender
    let withSender: String
    // Room events already name whoever caused them.
    if isDirect || sender.isEmpty || sender == trimmedRoomName || preview?.isRoomEvent == true {
      withSender = previewText
    } else {
      withSender = "\(sender): \(previewText)"
    }
    return isMention ? "@ \(withSender)" : withSender
  }

  private var previewText: String {
    let text = preview?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return text.isEmpty ? "New message" : text
  }

  private var trimmedRoomName: String {
    roomName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
  }

  private var trimmedSender: String {
    (senderName ?? senderId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

/// Decoded `MessagePreviewData` from `native/hub/src/dto/previews.rs`. Only
/// the fields needed for a text alert are read; `type` stays a string so a
/// variant added on the Rust side still decodes.
struct NotificationPreview: Decodable {
  enum CodingKeys: String, CodingKey {
    case type = "type"
    case body = "body"
    case caption = "caption"
    case name = "name"
    case question = "question"
  }

  let type: String
  let body: String?
  let caption: String?
  let name: String?
  let question: String?

  var isRoomEvent: Bool {
    type == "roomEvent"
  }

  /// English wording of `MessagePreview.describe` in Dart.
  var text: String {
    switch type {
    case "text":
      return body ?? ""
    case "image":
      return caption ?? "Image"
    case "video":
      return caption ?? "Video"
    case "audio":
      return "Audio"
    case "voiceMessage":
      return "Voice message"
    case "file":
      return "File: \(name ?? "Attachment")"
    case "sticker":
      return body.map { "\($0) Sticker" } ?? "Sticker"
    case "poll":
      return "Poll: \(question ?? "")"
    case "unableToDecrypt":
      return "Unable to decrypt message"
    case "encrypted":
      return "Encrypted message"
    case "deleted":
      return "Message deleted"
    case "incomingCall":
      return "Incoming call"
    case "sending":
      return "Sending…"
    case "invitation":
      return "Invited you to this room"
    // Listed so the contract test sees every Rust variant handled on purpose;
    // room events need the localized wording only the app has.
    case "roomEvent", "message":
      return "Message"
    default:
      return "Message"
    }
  }
}

/// Blocking entry points of the Rust hub declared in `MeteorHub.h`.
enum MeteorHub {
  private static let appGroupIdentifier = "group.cc.lxy.meteor"
  private static let dataDirectoryName = "meteor"

  /// Session store shared with the app through the App Group container.
  static func dataDirectory() -> String? {
    FileManager.default
      .containerURL(forSecurityApplicationGroupIdentifier: appGroupIdentifier)?
      .appendingPathComponent(dataDirectoryName)
      .path
  }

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
