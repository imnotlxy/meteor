// Where the share extension keeps what another app shared while it sends it:
// a folder of its own, which goes once the share is over.
import Foundation

/// A small picture of a shared picture or video.
struct StagedThumbnail: Equatable {
  var path: String
  var mimeType: String
  var width: Int
  var height: Int
}

/// A file of a share, copied to [path]: a folder of its own and [name], so
/// that names a case-insensitive volume takes for one cannot collide.
struct StagedFile: Equatable {
  var path: String
  var name: String
  var mimeType: String?
  var size: Int64
  var width: Int?
  var height: Int?
  var durationMillis: Int?
  var isAnimated = false
  /// The small copy of a picture that goes with its message, or the still
  /// of a video.
  var thumbnail: StagedThumbnail?
  /// A small copy of a picture for the sheet to show.
  var previewPath: String?
}

enum SharedFileNames {
  private static let maxNameBytes = 200

  /// A name for a file the sender named [name] that stays inside the share's
  /// folder and within the length file systems allow.
  static func safe(_ name: String?) -> String {
    let replaced = String(
      String.UnicodeScalarView(
        (name ?? "").unicodeScalars.map { scalar in
          scalar == "/" || scalar == "\\" || scalar.value < 0x20 ? "_" : scalar
        }
      )
    )
    let cleaned = String(
      replaced.trimmingCharacters(in: .whitespaces).drop { $0 == "." }
    )
    var bounded = cleaned
    if cleaned.utf8.count > maxNameBytes {
      let dot = cleaned.lastIndex(of: ".")
      let extensionLength = dot.map { cleaned.distance(from: $0, to: cleaned.endIndex) - 1 } ?? 0
      let fileExtension = (1...16).contains(extensionLength) ? String(cleaned[dot!...]) : ""
      // Combining marks make a few characters as many bytes as they like.
      let suffix = fileExtension.utf8.count < maxNameBytes ? fileExtension : ""
      var stem = String(cleaned.dropLast(suffix.count))
      while !stem.isEmpty && (stem + suffix).utf8.count > maxNameBytes {
        stem.removeLast()
      }
      bounded = stem + suffix
    }
    return bounded.isEmpty ? "shared" : bounded
  }

  /// [name], numbered when another file of the share took it already.
  static func unique(_ name: String, taken: Set<String>) -> String {
    if !taken.contains(name) {
      return name
    }
    let dot = name.lastIndex(of: ".").flatMap { $0 > name.startIndex ? $0 : nil }
    let stem = dot.map { String(name[..<$0]) } ?? name
    let fileExtension = dot.map { String(name[$0...]) } ?? ""
    var number = 2
    while taken.contains("\(stem) (\(number))\(fileExtension)") {
      number += 1
    }
    return "\(stem) (\(number))\(fileExtension)"
  }
}

/// The shares being sent, each a folder `<id>` of files. While an extension
/// has a share, it holds a lock on `<id>.lock`, so the next one tells a share
/// under way from one an extension that was killed left behind.
final class ShareStaging {
  static let appGroupIdentifier = "group.cc.lxy.meteor"

  let root: URL
  private let fileManager = FileManager.default

  init(root: URL) {
    self.root = root
  }

  /// In the extension's own temporary folder, which no other process reads.
  static func ofExtension() -> ShareStaging {
    ShareStaging(
      root: FileManager.default.temporaryDirectory
        .appendingPathComponent("share_staging", isDirectory: true))
  }

  /// Starts a share for the extension to fill.
  func begin() throws -> ShareDraft {
    try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
    let id = UUID().uuidString
    let lock = open(lockURL(id).path, O_CREAT | O_RDWR | O_EXLOCK | O_CLOEXEC, 0o600)
    if lock < 0 {
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    do {
      try fileManager.createDirectory(at: folderURL(id), withIntermediateDirectories: false)
    } catch {
      unlink(lockURL(id).path)
      close(lock)
      throw error
    }
    return ShareDraft(staging: self, id: id, lock: lock)
  }

  /// Deletes the shares no extension holds any more.
  func removeLeftBehind() {
    let names = (try? fileManager.contentsOfDirectory(atPath: root.path)) ?? []
    for id in Set(names.map({ String($0.prefix { $0 != "." }) })) {
      // A share unlinks its lock before it closes it, so once the lock is
      // ours or gone, nobody has the share.
      let lock = open(lockURL(id).path, O_RDONLY | O_EXLOCK | O_NONBLOCK | O_CLOEXEC)
      if lock < 0 && errno != ENOENT {
        continue
      }
      try? fileManager.removeItem(at: folderURL(id))
      if lock >= 0 {
        unlink(lockURL(id).path)
        close(lock)
      }
    }
  }

  func folderURL(_ id: String) -> URL {
    root.appendingPathComponent(id, isDirectory: true)
  }

  func lockURL(_ id: String) -> URL {
    root.appendingPathComponent("\(id).lock")
  }
}

/// A share the extension is reading and then sending.
final class ShareDraft {
  let id: String
  private let staging: ShareStaging
  private var lock: Int32
  private var texts: [String] = []
  var files: [StagedFile] = []
  private(set) var unreadableCount = 0
  private var nextSlot = 0

  fileprivate init(staging: ShareStaging, id: String, lock: Int32) {
    self.staging = staging
    self.id = id
    self.lock = lock
  }

  deinit {
    discard()
  }

  var text: String? {
    let text = texts
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
      .joined(separator: "\n")
    return text.isEmpty ? nil : text
  }

  /// An item's own text is often also one of its attachments.
  func addText(_ text: String) {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if texts.contains(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed }) {
      return
    }
    texts.append(text)
  }

  func addUnreadable() {
    unreadableCount += 1
  }

  /// Copies [source] into the share. `copyItem` streams the file, or clones
  /// it on APFS, so a large video never sits in the extension's memory. A
  /// copy that fails leaves nothing behind.
  @discardableResult
  func addFile(
    copying source: URL,
    name: String?,
    mimeType: String?,
    copier: (URL, URL) throws -> Void = FileManager.default.copyItem
  ) throws -> StagedFile {
    let fileName = SharedFileNames.unique(
      SharedFileNames.safe(name ?? source.lastPathComponent),
      taken: Set(files.map(\.name))
    )
    let slotFolder = newFolder()
    let target = slotFolder.appendingPathComponent(fileName)
    let fileManager = FileManager.default
    let source = source.resolvingSymlinksInPath()
    // A folder would be copied whole, however large.
    guard try fileManager.attributesOfItem(atPath: source.path)[.type] as? FileAttributeType
      == .typeRegular
    else {
      throw CocoaError(.fileReadUnsupportedScheme)
    }
    try fileManager.createDirectory(at: slotFolder, withIntermediateDirectories: false)
    do {
      try copier(source, target)
      let file = StagedFile(
        path: target.path,
        name: fileName,
        mimeType: mimeType,
        size: ShareDraft.size(of: target)
      )
      files.append(file)
      return file
    } catch {
      try? fileManager.removeItem(at: slotFolder)
      throw error
    }
  }

  /// A folder of the share nothing is in yet, not created.
  func newFolder() -> URL {
    let slot = String(nextSlot)
    nextSlot += 1
    return staging.folderURL(id).appendingPathComponent(slot, isDirectory: true)
  }

  static func size(of url: URL) -> Int64 {
    let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
    return (attributes?[.size] as? NSNumber)?.int64Value ?? 0
  }

  /// The share as Dart takes it on `cc.lxy.meteor/share_extension`.
  var channelValue: [String: Any] {
    var value: [String: Any] = [
      "id": id,
      "files": files.map { file -> [String: Any] in
        var map: [String: Any] = ["path": file.path, "name": file.name, "size": file.size]
        map["mimeType"] = file.mimeType
        map["width"] = file.width
        map["height"] = file.height
        map["durationMillis"] = file.durationMillis
        map["isAnimated"] = file.isAnimated
        map["previewPath"] = file.previewPath
        if let thumbnail = file.thumbnail {
          map["thumbnail"] = [
            "path": thumbnail.path,
            "mimeType": thumbnail.mimeType,
            "width": thumbnail.width,
            "height": thumbnail.height,
          ]
        }
        return map
      },
      "unreadableCount": unreadableCount,
    ]
    value["text"] = text
    return value
  }

  /// Drops the share's files, once it is sent or given up.
  func discard() {
    guard lock >= 0 else {
      return
    }
    try? FileManager.default.removeItem(at: staging.folderURL(id))
    unlink(staging.lockURL(id).path)
    close(lock)
    lock = -1
  }
}
