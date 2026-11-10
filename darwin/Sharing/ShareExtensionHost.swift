// The native side of the share extension's sheet, which Flutter draws: reads
// what the other app shared for Dart and ends the extension when Dart says
// the share is sent or given up.
#if os(iOS)
import Flutter
#elseif os(macOS)
import FlutterMacOS
#endif
import Foundation

/// Answers `cc.lxy.meteor/share_extension`.
final class ShareExtensionHost {
  /// The name `shareExtensionMain` has in `lib/main.dart`.
  static let dartEntrypoint = "shareExtensionMain"

  private let channel: FlutterMethodChannel
  private weak var context: NSExtensionContext?
  private let onFinished: () -> Void
  private var draft: ShareDraft?

  /// [onFinished] runs once the extension's request is completed, for the
  /// owner to stop the engine.
  init(
    messenger: FlutterBinaryMessenger,
    context: NSExtensionContext?,
    onFinished: @escaping () -> Void
  ) {
    channel = FlutterMethodChannel(name: "cc.lxy.meteor/share_extension", binaryMessenger: messenger)
    self.context = context
    self.onFinished = onFinished
    channel.setMethodCallHandler { [weak self] call, result in
      self?.handle(call, result: result)
    }
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "dataDir":
      // Where the app keeps its accounts, see `AppDataDirectory` in Dart.
      result(
        FileManager.default
          .containerURL(forSecurityApplicationGroupIdentifier: ShareStaging.appGroupIdentifier)?
          .appendingPathComponent("meteor", isDirectory: true).path)
    case "load":
      load(result: result)
    case "done":
      result(nil)
      finish { $0.completeRequest(returningItems: nil) }
    case "cancel":
      result(nil)
      finish { $0.cancelRequest(withError: CocoaError(.userCancelled)) }
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func load(result: @escaping FlutterResult) {
    let staging = ShareStaging.ofExtension()
    staging.removeLeftBehind()
    guard let draft = try? staging.begin() else {
      result(FlutterError(code: "unavailable", message: "No room to keep the share", details: nil))
      return
    }
    self.draft = draft
    let items = context?.inputItems.compactMap { $0 as? NSExtensionItem } ?? []
    ShareItemLoader.load(items, into: draft) {
      DispatchQueue.global(qos: .userInitiated).async {
        ShareMedia.describe(draft)
        DispatchQueue.main.async {
          result(draft.channelValue)
        }
      }
    }
  }

  private func finish(_ complete: (NSExtensionContext) -> Void) {
    draft?.discard()
    draft = nil
    channel.setMethodCallHandler(nil)
    if let context {
      complete(context)
    }
    onFinished()
  }
}
