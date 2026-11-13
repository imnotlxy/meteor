import Flutter
import UIKit
import UniformTypeIdentifiers

/// Reads images and files off the pasteboard for the
/// `cc.lxy.meteor/attachment_transfer` channel.
///
/// iOS asks the user before an app reads what another app copied, so a
/// paste first tells from the types alone, which it may read freely, whether
/// there is anything to attach, and only then reads it: a paste of text
/// leaves the reading, and the one question, to Flutter's text paste.
/// Pasted files are written into [PastedFiles], which Dart deletes when it
/// is done with them.
final class AttachmentClipboard: NSObject, FlutterPlugin {
  private let pasted = PastedFiles(
    root: PastedFiles.root(in: FileManager.default.temporaryDirectory))

  /// File work of pastes, one at a time and in order.
  private let files = DispatchQueue(label: "cc.lxy.meteor.files.pasted_files")

  private static var clearedEarlierPastes = false

  static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: "cc.lxy.meteor/attachment_transfer",
      binaryMessenger: registrar.messenger()
    )
    let clipboard = AttachmentClipboard()
    // Once per process, before any paste of it, on the same queue.
    if !clearedEarlierPastes {
      clearedEarlierPastes = true
      clipboard.files.async { [pasted = clipboard.pasted] in pasted.clear() }
    }
    registrar.addMethodCallDelegate(clipboard, channel: channel)
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "mayHoldAttachment":
      result(offer() != .nothing)
    case "read":
      read(result)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func offer() -> ClipboardOffer {
    ClipboardOffer.of(UIPasteboard.general.types(forItemSet: nil) ?? [])
  }

  private func read(_ result: @escaping FlutterResult) {
    let offer = offer()
    let reply: ([String: Any]?) -> Void = { answer in
      DispatchQueue.main.async { result(answer) }
    }
    switch offer {
    case .nothing:
      result(nil)
    case .image(let index, let candidates):
      files.async {
        reply(Self.imageAnswer(PastedImage.choose(candidates) { Self.data(of: $0, at: index) }))
      }
    case .files(let items):
      // Names are metadata, which the system hands out without asking.
      let providers = UIPasteboard.general.itemProviders
      let named = items.map { item in
        (
          name: Self.name(
            providers.indices.contains(item.index) ? providers[item.index].suggestedName : nil,
            type: item.type),
          read: { Self.data(of: item.type, at: item.index) }
        )
      }
      files.async { [pasted] in
        reply(Self.filesAnswer(pasted.paste(named)))
      }
    }
  }

  /// Reading another app's copy is where iOS asks the user, unless they set
  /// Meteor's "Paste from Other Apps" to Allow or Deny; the read waits for
  /// their answer and gives nothing when they decline. It runs on the main
  /// thread, as UIKit's own pastes do; called on [files], which the main
  /// thread never waits for.
  private static func data(of type: String, at index: Int) -> Data? {
    DispatchQueue.main.sync {
      UIPasteboard.general.data(forPasteboardType: type, inItemSet: IndexSet(integer: index))?
        .first
    }
  }

  private static func name(_ suggested: String?, type: String) -> String {
    PastedFiles.withExtension(
      suggested ?? "pasted", UTType(type)?.preferredFilenameExtension)
  }

  private static func imageAnswer(_ outcome: PastedImage.Outcome) -> [String: Any] {
    switch outcome {
    case .image(let bytes, let mimeType):
      return [
        "kind": "image",
        "mimeType": mimeType,
        "bytes": FlutterStandardTypedData(bytes: bytes),
      ]
    case .failure(let error):
      return ["kind": "imageError", "error": error]
    case .declined:
      return ["kind": "declined"]
    }
  }

  private static func filesAnswer(_ paste: PastedFiles.Paste) -> [String: Any] {
    switch paste {
    case .declined:
      return ["kind": "declined"]
    case .files(let folder, let paths, let failed):
      var answer: [String: Any] = [
        "kind": "files",
        "paths": paths,
        "failures": failed.map { ["name": $0, "error": "unreadable"] },
      ]
      if let folder {
        answer["temporaryDirectory"] = folder.path
      }
      return answer
    }
  }
}
