import Foundation
import UniformTypeIdentifiers

/// What a copied image puts on the pasteboard.
enum CopiedImage {
  /// One item with the PNG and, when it is another image format, the
  /// original as it was sent.
  static func pasteboardItem(png: Data, original: Data?, originalMimeType: String?)
    -> [String: Any]
  {
    var item: [String: Any] = [UTType.png.identifier: png]
    if let original, !original.isEmpty, let originalType = originalType(of: originalMimeType) {
      item[originalType] = original
    }
    return item
  }

  private static func originalType(of mimeType: String?) -> String? {
    guard
      let mimeType, mimeType != "image/png",
      let type = UTType(mimeType: mimeType), type.conforms(to: .image)
    else {
      return nil
    }
    return type.identifier
  }
}
