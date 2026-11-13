import Foundation
import UniformTypeIdentifiers

/// What a paste would take from the pasteboard, told from the types of its
/// items alone, which iOS lets an app read without asking the user.
enum ClipboardOffer: Equatable {
  /// Only text, links and rich text: the paste inserts text.
  case nothing

  /// One item that is an image, by its index on the pasteboard, with the
  /// types to try, best first.
  case image(index: Int, candidates: [String])

  /// Items to attach as files, by their index on the pasteboard, each with
  /// the type to read it as.
  case files([PastedItem])

  struct PastedItem: Equatable {
    let index: Int
    let type: String
  }

  /// Sent as they are; the other bitmap formats are converted to PNG.
  static let sentAsIs: [(type: String, mimeType: String)] = [
    (UTType.png.identifier, "image/png"),
    (UTType.jpeg.identifier, "image/jpeg"),
    (UTType.gif.identifier, "image/gif"),
    (UTType.webP.identifier, "image/webp"),
  ]

  static let converted = [
    UTType.heic.identifier,
    UTType.tiff.identifier,
    UTType.bmp.identifier,
  ]

  /// What the items of [itemTypes], each item's types in the order the
  /// source gave them, offer.
  static func of(_ itemTypes: [[String]]) -> ClipboardOffer {
    let offered = itemTypes.enumerated().compactMap { index, types in
      attachmentType(among: types).map { (index: index, types: types, type: $0) }
    }
    if offered.isEmpty {
      return .nothing
    }
    // Several images are files: an attachment each.
    if offered.count == 1, UTType(offered[0].type)?.conforms(to: .image) == true {
      let candidates = imageCandidates(among: offered[0].types)
      if !candidates.isEmpty {
        return .image(index: offered[0].index, candidates: candidates)
      }
    }
    return .files(offered.map { PastedItem(index: $0.index, type: $0.type) })
  }

  /// The image formats among [types] a paste can take, in the order the
  /// other platforms try them: what is sent as it is before what has to be
  /// converted.
  static func imageCandidates(among types: [String]) -> [String] {
    let available = Set(types)
    return (sentAsIs.map(\.type) + converted).filter(available.contains)
  }

  /// The first of [types] that is a file to attach rather than text, a link
  /// or the private format of the app that copied it, which no other app
  /// declares. A document comes before an image, which is only its preview
  /// in whatever order the source gave them. A file URL is a link: it points
  /// into the sandbox of the app that copied it, which Meteor can't read.
  static func attachmentType(among types: [String]) -> String? {
    let attachable = types.filter { identifier in
      guard let type = UTType(identifier), type.isDeclared, !type.isDynamic else {
        return false
      }
      return type.conforms(to: .data) && !textual.contains { type.conforms(to: $0) }
    }
    return attachable.first { UTType($0)?.conforms(to: .image) == false } ?? attachable.first
  }

  /// What text editors and browsers put on the pasteboard next to copied
  /// text, which pastes as text.
  private static let textual: [UTType] = [
    .text, .url, .rtfd, .flatRTFD, .webArchive, .propertyList, .json, .xml,
  ]

  static func mimeType(of type: String) -> String? {
    sentAsIs.first { $0.type == type }?.mimeType
  }
}
