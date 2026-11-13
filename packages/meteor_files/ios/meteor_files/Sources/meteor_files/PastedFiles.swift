import Foundation

/// The files a paste took from the pasteboard, which hands over their data,
/// written each paste to a folder of its own under [root] that Dart deletes
/// once it is done with them. A process starts by deleting what an earlier
/// one left.
struct PastedFiles {
  let root: URL

  static func root(in temporaryDirectory: URL) -> URL {
    temporaryDirectory.appendingPathComponent("meteor_files/pasted", isDirectory: true)
  }

  func clear() {
    try? FileManager.default.removeItem(at: root)
  }

  func newFolder() throws -> URL {
    let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
  }

  enum Paste: Equatable {
    /// No item gave any data, which is what reading another app's copy
    /// gives once the user declined to let Meteor paste it.
    case declined

    /// The copies, in [folder] unless none could be made, and the names of
    /// the items that could not be read or written.
    case files(folder: URL?, paths: [String], failed: [String])
  }

  /// Writes each item's data, which its `read` gives, into a new folder as
  /// its name, made safe and unique.
  func paste(_ items: [(name: String, read: () -> Data?)]) -> Paste {
    let folder: URL
    do {
      folder = try newFolder()
    } catch {
      return .files(folder: nil, paths: [], failed: items.map(\.name))
    }
    var paths: [String] = []
    var failed: [String] = []
    var taken = Set<String>()
    var readAny = false
    for item in items {
      let data = item.read()
      readAny = readAny || data != nil
      guard let data else {
        failed.append(item.name)
        continue
      }
      let unique = Self.uniqueName(Self.safeName(item.name), taken: taken)
      let target = folder.appendingPathComponent(unique, isDirectory: false)
      do {
        try data.write(to: target, options: .withoutOverwriting)
        taken.insert(unique)
        paths.append(target.path)
      } catch {
        failed.append(item.name)
      }
    }
    if paths.isEmpty {
      try? FileManager.default.removeItem(at: folder)
    }
    if !readAny {
      return .declined
    }
    return .files(folder: paths.isEmpty ? nil : folder, paths: paths, failed: failed)
  }

  private static let maxNameBytes = 200

  /// [name] without separators or control characters, and short enough for
  /// any file system.
  static func safeName(_ name: String?) -> String {
    let replaced = String(
      (name ?? "").unicodeScalars.map { scalar -> Character in
        scalar == "/" || scalar == "\\" || scalar.value < 0x20 ? "_" : Character(scalar)
      })
    var cleaned = Substring(replaced.trimmingCharacters(in: .whitespaces))
    while cleaned.first == "." {
      cleaned = cleaned.dropFirst()
    }
    var bounded = String(cleaned)
    if bounded.utf8.count > maxNameBytes {
      let dot = bounded.lastIndex(of: ".")
      let fileExtension = dot.map { String(bounded[bounded.index(after: $0)...]) }
      let suffix = fileExtension.flatMap { (1...16).contains($0.count) ? ".\($0)" : nil } ?? ""
      var stem = String(bounded.dropLast(suffix.count))
      while (stem + suffix).utf8.count > maxNameBytes {
        stem.removeLast()
      }
      bounded = stem + suffix
    }
    return bounded.isEmpty ? "pasted" : bounded
  }

  static func uniqueName(_ name: String, taken: Set<String>) -> String {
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

  /// [name] with [fileExtension] when it has none, since the app tells what
  /// a file is by its name.
  static func withExtension(_ name: String, _ fileExtension: String?) -> String {
    guard let fileExtension, !fileExtension.isEmpty, !name.contains(".") else {
      return name
    }
    return "\(name).\(fileExtension)"
  }
}
