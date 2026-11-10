import Foundation
import os

/// Decoded `PushNotificationData` from `native/meteor-dto/src/push.rs`, shared by
/// the iOS and macOS Notification Service Extensions.
///
/// The coding keys are spelled out because
/// `test/services/push/notification_service_contract_test.dart` checks them
/// against `native/meteor-dto/src/fixtures/push_notification_data.json`, the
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
    case awaitingKey = "awaitingKey"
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
  /// Shows as encrypted so far: resolving again waits for the key.
  let awaitingKey: Bool

  var displayTitle: String {
    let name = trimmedRoomName
    return name.isEmpty ? "Meteor" : name
  }

  var displaySender: String {
    let sender = trimmedSender
    return sender.isEmpty ? displayTitle : sender
  }

  /// The message itself, without any sender attribution unless it is an
  /// emote, which reads as an action of its sender.
  var messagePreview: String {
    let text = emoteText ?? previewText
    return isMention ? "@ \(text)" : text
  }

  /// Mirrors `PushNotificationContent.displayBody` in Dart: the sender is
  /// prefixed in group rooms and omitted in direct chats, while an emote
  /// always names its sender in front of the action.
  var displayBody: String {
    let sender = trimmedSender
    let withSender: String
    if let emoteText {
      withSender = emoteText
    } else if isDirect || sender.isEmpty || sender == trimmedRoomName || preview?.isRoomEvent == true {
      // Room events already name whoever caused them.
      withSender = previewText
    } else {
      withSender = "\(sender): \(previewText)"
    }
    return isMention ? "@ \(withSender)" : withSender
  }

  /// English wording of `messageEmote` in Dart.
  private var emoteText: String? {
    let text = preview?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let sender = trimmedSender
    guard preview?.isEmote == true, !text.isEmpty, !sender.isEmpty else { return nil }
    return "* \(sender) \(text)"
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

/// Decoded `MessagePreviewData` from `native/meteor-dto/src/previews.rs`. Only
/// the fields needed for a text alert are read; `type` stays a string so a
/// variant added on the Rust side still decodes.
struct NotificationPreview: Decodable {
  enum CodingKeys: String, CodingKey {
    case type = "type"
    case body = "body"
    case caption = "caption"
    case name = "name"
    case question = "question"
    case isEmote = "isEmote"
    case isVideo = "isVideo"
  }

  let type: String
  let body: String?
  let caption: String?
  let name: String?
  let question: String?
  let isEmote: Bool?
  let isVideo: Bool?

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
    case "call":
      return isVideo == true ? "Video call" : "Voice call"
    case "sending":
      return "Sending…"
    case "invitation":
      return "Invited you to this room"
    // Listed so the contract test sees every Rust variant handled on purpose;
    // room events need the localized wording only the app has, and a reaction
    // is a preview of the room list alone.
    case "roomEvent", "message", "reaction":
      return "Message"
    default:
      return "Message"
    }
  }
}

/// Blocking entry points of the Rust hub (`native/hub/src/ffi/mod.rs`).
///
/// Flutter builds hub as a native asset into the containing app's
/// `hub.framework` only after the extension is linked, so the extension
/// uses that same library through a runpath into the app's `Frameworks`
/// directory instead of linking a copy of its own. On iOS it loads it at run
/// time. The macOS sandbox lets an extension open the app's frameworks only
/// while the process starts, so there it is linked through `macos/hub.tbd`
/// and its entry points are looked up among the images already loaded.
enum MeteorHub {
  private typealias FetchNotification = @convention(c) (
    UnsafePointer<CChar>, UnsafePointer<CChar>?, UnsafePointer<CChar>, UnsafePointer<CChar>,
    Bool, OpaquePointer?
  ) -> UnsafeMutablePointer<CChar>?
  private typealias StringFree = @convention(c) (UnsafeMutablePointer<CChar>) -> Void
  private typealias WorkNew = @convention(c) () -> OpaquePointer?
  private typealias WorkCall = @convention(c) (OpaquePointer?) -> Void

  private struct EntryPoints {
    let fetch: FetchNotification
    let free: StringFree
    let workNew: WorkNew
    let workCancel: WorkCall
    let workFree: WorkCall
  }

  private static let appGroupIdentifier = "group.cc.lxy.meteor"
  private static let dataDirectoryName = "meteor"
  private static let accountKey = "meteor_account"

  private static let libraryPath = "@rpath/hub.framework/hub"
  #if os(macOS)
    /// `RTLD_DEFAULT`, a macro Swift does not import.
    private static let alreadyLoadedImages = UnsafeMutableRawPointer(bitPattern: -2)
  #endif
  private static let log = OSLog(subsystem: "cc.lxy.meteor.NotificationService", category: "hub")

  private static let entryPoints: EntryPoints? = {
    #if os(macOS)
      let library = alreadyLoadedImages
    #else
      guard let library = dlopen(libraryPath, RTLD_NOW) else {
        logLoadFailure("Cannot load \(libraryPath)")
        return nil
      }
    #endif
    guard
      let fetch = symbol("meteor_fetch_notification", in: library),
      let free = symbol("meteor_string_free", in: library),
      let workNew = symbol("meteor_work_new", in: library),
      let workCancel = symbol("meteor_work_cancel", in: library),
      let workFree = symbol("meteor_work_free", in: library)
    else {
      return nil
    }
    return EntryPoints(
      fetch: unsafeBitCast(fetch, to: FetchNotification.self),
      free: unsafeBitCast(free, to: StringFree.self),
      workNew: unsafeBitCast(workNew, to: WorkNew.self),
      workCancel: unsafeBitCast(workCancel, to: WorkCall.self),
      workFree: unsafeBitCast(workFree, to: WorkCall.self)
    )
  }()

  /// What the system can end. The hub's side of it lives as long as this
  /// does, so a call still running keeps it by holding on to this.
  final class Work {
    fileprivate let handle: OpaquePointer?

    init() {
      handle = entryPoints?.workNew()
    }

    /// The hub returns from what it runs, with what it has.
    func cancel() {
      entryPoints?.workCancel(handle)
    }

    deinit {
      entryPoints?.workFree(handle)
    }
  }

  private static func symbol(_ name: String, in library: UnsafeMutableRawPointer?)
    -> UnsafeMutableRawPointer?
  {
    guard let symbol = dlsym(library, name) else {
      logLoadFailure("Cannot find \(name) in \(libraryPath)")
      return nil
    }
    return symbol
  }

  private static func logLoadFailure(_ failure: String) {
    let reason = dlerror().map { String(cString: $0) } ?? "unknown error"
    os_log("%{public}@: %{public}@", log: log, type: .error, failure, reason)
  }

  /// Session store shared with the app through the App Group container.
  static func dataDirectory() -> String? {
    FileManager.default
      .containerURL(forSecurityApplicationGroupIdentifier: appGroupIdentifier)?
      .appendingPathComponent(dataDirectoryName)
      .path
  }

  /// The account a push names: at the top level when the gateway merged the
  /// pusher's `default_payload` into it (Sygnal), otherwise in the pusher data
  /// it passes on as JSON in `devices` (hedwig). Mirrors
  /// `PushMessage.fromData` in Dart.
  static func accountId(in userInfo: [AnyHashable: Any]) -> String? {
    if let account = userInfo[accountKey] as? String, !account.isEmpty {
      return account
    }
    guard
      let devices = (userInfo["devices"] as? String)?.data(using: .utf8),
      let decoded = try? JSONSerialization.jsonObject(with: devices) as? [[String: Any]],
      let data = decoded.first?["data"] as? [String: Any],
      let payload = data["default_payload"] as? [String: Any],
      let account = payload[accountKey] as? String,
      !account.isEmpty
    else {
      return nil
    }
    return account
  }

  static func fetchNotification(
    dataDirectory: String,
    accountId: String?,
    roomId: String,
    eventId: String,
    waitForKey: Bool,
    work: Work
  ) -> ResolvedNotification? {
    guard
      let hub = entryPoints,
      let raw = withOptionalCString(accountId, {
        hub.fetch(dataDirectory, $0, roomId, eventId, waitForKey, work.handle)
      })
    else {
      return nil
    }
    defer { hub.free(raw) }
    let json = Data(String(cString: raw).utf8)
    return try? JSONDecoder().decode(ResolvedNotification.self, from: json)
  }

  private static func withOptionalCString<Result>(
    _ string: String?,
    _ body: (UnsafePointer<CChar>?) -> Result
  ) -> Result {
    guard let string else {
      return body(nil)
    }
    return string.withCString(body)
  }
}
