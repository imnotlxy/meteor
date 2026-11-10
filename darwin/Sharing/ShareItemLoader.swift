// Reads what the share sheet passes the extension into a share draft.
import Foundation
import UniformTypeIdentifiers

/// Copies the attachments of a share sheet's items into a [ShareDraft], one
/// after another, so that at most one file the system made for the extension
/// exists at a time.
final class ShareItemLoader {
  private let draft: ShareDraft
  private var providers: [NSItemProvider]
  private let completion: () -> Void

  /// Calls [completion] on the main queue once every attachment of [items]
  /// is in [draft] or counted as unreadable.
  static func load(
    _ items: [NSExtensionItem],
    into draft: ShareDraft,
    completion: @escaping () -> Void
  ) {
    var providers: [NSItemProvider] = []
    for item in items {
      if let text = item.attributedContentText?.string {
        draft.addText(text)
      }
      providers.append(contentsOf: item.attachments ?? [])
    }
    ShareItemLoader(draft: draft, providers: providers, completion: completion).next()
  }

  private init(draft: ShareDraft, providers: [NSItemProvider], completion: @escaping () -> Void) {
    self.draft = draft
    self.providers = providers
    self.completion = completion
  }

  private func next() {
    guard !providers.isEmpty else {
      DispatchQueue.main.async(execute: completion)
      return
    }
    load(providers.removeFirst()) { [self] in
      next()
    }
  }

  private func load(_ provider: NSItemProvider, then: @escaping () -> Void) {
    let types = provider.registeredTypeIdentifiers.compactMap { UTType($0) }
    let dataType = types.first(where: Self.isData)
    if types.contains(.fileURL) {
      // The file itself, under its own name: the copy the system would make
      // for `loadFileRepresentation` is named after its type.
      _ = provider.loadObject(ofClass: NSURL.self) { [self] object, _ in
        if let url = object as? URL, url.isFileURL, copy(url, name: nil) {
          then()
        } else if let dataType {
          loadFile(provider, type: dataType, then: then)
        } else {
          draft.addUnreadable()
          then()
        }
      }
    } else if let dataType {
      loadFile(provider, type: dataType, then: then)
    } else if types.contains(where: { $0.conforms(to: .url) }) {
      _ = provider.loadObject(ofClass: NSURL.self) { [self] object, _ in
        if let url = object as? URL {
          draft.addText(url.absoluteString)
        } else {
          draft.addUnreadable()
        }
        then()
      }
    } else if types.contains(where: { $0.conforms(to: .text) }) {
      _ = provider.loadObject(ofClass: NSString.self) { [self] object, _ in
        if let text = object as? String {
          draft.addText(text)
        } else {
          draft.addUnreadable()
        }
        then()
      }
    } else {
      draft.addUnreadable()
      then()
    }
  }

  /// Text another app shares is no file, unless it names one by its URL.
  private static func isData(_ type: UTType) -> Bool {
    type.conforms(to: .data) && !type.conforms(to: .url) && !type.conforms(to: .text)
  }

  private func loadFile(_ provider: NSItemProvider, type: UTType, then: @escaping () -> Void) {
    // The file is the system's copy and is deleted once this returns, so it
    // is copied right here.
    _ = provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { [self] url, _ in
      // Named after the provider's suggested name already.
      if url.map({ copy($0, name: nil, type: type) }) != true {
        draft.addUnreadable()
      }
      then()
    }
  }

  /// Whether [url] could be copied into the share.
  private func copy(_ url: URL, name: String?, type: UTType? = nil) -> Bool {
    let type = type ?? UTType(filenameExtension: url.pathExtension)
    let accessing = url.startAccessingSecurityScopedResource()
    defer {
      if accessing {
        url.stopAccessingSecurityScopedResource()
      }
    }
    return (try? draft.addFile(
      copying: url,
      name: name ?? url.lastPathComponent,
      mimeType: type?.preferredMIMEType
    )) != nil
  }
}
