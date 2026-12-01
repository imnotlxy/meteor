import Foundation
import os

/// Decoded `PushNotificationData` from `native/meteor-dto/src/push.rs`, shared by
/// the iOS and macOS Notification Service Extensions.
///
/// The hub decides whether the event shows and words it, in the app's
/// language: `status` says whether, `title`, `body` and `text` what. Nothing
/// here words anything.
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
    case roomAvatarPath = "roomAvatarPath"
    case isDirect = "isDirect"
    case senderId = "senderId"
    case senderName = "senderName"
    case isNoisy = "isNoisy"
    case awaitingKey = "awaitingKey"
    case title = "title"
    case body = "body"
    case text = "text"
  }

  let status: Status
  let roomId: String
  let roomAvatarPath: String?
  let isDirect: Bool
  let senderId: String?
  let senderName: String?
  let isNoisy: Bool
  /// Shows as encrypted so far: resolving again waits for the key.
  let awaitingKey: Bool
  /// The notification's heading, `nil` where nothing shows.
  let title: String?
  /// What the notification says, naming the sender where the title does not.
  let body: String?
  /// `body` without the sender, for where the system shows the sender itself.
  let text: String?

  /// The app's name stands in where the hub gave no heading.
  var displayTitle: String {
    title ?? "Meteor"
  }

  var displaySender: String {
    let sender = (senderName ?? senderId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    return sender.isEmpty ? displayTitle : sender
  }

  /// The message itself, without naming its sender in front.
  var messagePreview: String {
    text ?? displayBody
  }

  var displayBody: String {
    body ?? ""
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
  private typealias MarkTold = @convention(c) (
    UnsafePointer<CChar>, UnsafePointer<CChar>?, UnsafePointer<CChar>, UnsafePointer<CChar>
  ) -> Int32
  private typealias SetNotificationLocales = @convention(c) (UnsafePointer<CChar>) -> Void

  private struct EntryPoints {
    let fetch: FetchNotification
    let free: StringFree
    let workNew: WorkNew
    let workCancel: WorkCall
    let workFree: WorkCall
    let markTold: MarkTold
    let setNotificationLocales: SetNotificationLocales
  }

  private static let appGroupIdentifier = "group.cc.lxy.meteor"
  private static let dataDirectoryName = "meteor"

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
      let workFree = symbol("meteor_work_free", in: library),
      let markTold = symbol("meteor_mark_told", in: library),
      let setNotificationLocales = symbol("meteor_set_notification_locales", in: library)
    else {
      return nil
    }
    return EntryPoints(
      fetch: unsafeBitCast(fetch, to: FetchNotification.self),
      free: unsafeBitCast(free, to: StringFree.self),
      workNew: unsafeBitCast(workNew, to: WorkNew.self),
      workCancel: unsafeBitCast(workCancel, to: WorkCall.self),
      workFree: unsafeBitCast(workFree, to: WorkCall.self),
      markTold: unsafeBitCast(markTold, to: MarkTold.self),
      setNotificationLocales: unsafeBitCast(
        setNotificationLocales, to: SetNotificationLocales.self)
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

  static func fetchNotification(
    dataDirectory: String,
    accountId: String?,
    roomId: String,
    eventId: String,
    waitForKey: Bool,
    work: Work
  ) -> ResolvedNotification? {
    guard let hub = entryPoints else {
      return nil
    }
    // The hub words the notification, in the language the app's settings
    // name or else the first of these that the app has.
    hub.setNotificationLocales(Locale.preferredLanguages.joined(separator: ","))
    guard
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

  /// Marks the event as told of, once for the app, this extension and any
  /// push of it again: `true` for the first to mark it, `false` after that,
  /// `nil` if it could not be marked.
  static func markTold(
    dataDirectory: String,
    accountId: String?,
    roomId: String,
    eventId: String
  ) -> Bool? {
    guard let hub = entryPoints else {
      return nil
    }
    let marked = withOptionalCString(accountId) {
      hub.markTold(dataDirectory, $0, roomId, eventId)
    }
    switch marked {
    case 1: return true
    case 0: return false
    default: return nil
    }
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
