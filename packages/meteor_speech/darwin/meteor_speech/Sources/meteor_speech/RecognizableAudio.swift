import Foundation

/// What the recognizer may read. It detects the format by the extension,
/// and the cached file is named after what the sender called it, so unless
/// that agrees with the MIME type the recognizer gets a clone named after
/// the type. A clone shares the file's blocks on APFS and is copied by the
/// file system elsewhere, so the recording is never read into memory.
struct RecognizableAudio {
  let url: URL
  private let isCopy: Bool

  init(at source: URL, named pathExtension: String) throws {
    guard FileManager.default.isReadableFile(atPath: source.path) else {
      throw CocoaError(.fileReadNoSuchFile)
    }
    if source.pathExtension.lowercased() == pathExtension {
      url = source
      isCopy = false
      return
    }
    url = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString)
      .appendingPathExtension(pathExtension)
    try FileManager.default.copyItem(at: source, to: url)
    isCopy = true
  }

  func discard() {
    if isCopy {
      try? FileManager.default.removeItem(at: url)
    }
  }
}
