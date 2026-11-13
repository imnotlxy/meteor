// Checks for the clipboard's Flutter-free logic, which `flutter test` cannot
// run. They run on a booted iOS simulator; on a Mac, from
// packages/meteor_files/ios:
//   S=meteor_files/Sources/meteor_files
//   xcrun --sdk iphonesimulator swiftc -target arm64-apple-ios26.0-simulator \
//     $S/ClipboardOffer.swift $S/PastedImage.swift $S/PastedFiles.swift \
//     $S/CopiedImage.swift checks/main.swift \
//     -o /tmp/meteor-files-checks \
//     && xcrun simctl spawn booted /tmp/meteor-files-checks
import Foundation
import ImageIO
import UniformTypeIdentifiers

var failures = 0

func check<T: Equatable>(_ name: String, _ got: T, equals expected: T) {
  if got != expected {
    failures += 1
    print("FAIL \(name): got \(got), expected \(expected)")
  }
}

// MARK: What a paste takes

let png = UTType.png.identifier
let jpeg = UTType.jpeg.identifier
let gif = UTType.gif.identifier
let heic = UTType.heic.identifier
let pdf = UTType.pdf.identifier
let plainText = UTType.utf8PlainText.identifier
let html = UTType.html.identifier
let rtf = UTType.rtf.identifier
let flatRTFD = UTType.flatRTFD.identifier
let webURL = UTType.url.identifier
let fileURL = UTType.fileURL.identifier

check("an empty pasteboard pastes text", ClipboardOffer.of([]), equals: .nothing)
check(
  "copied text, rich text and links paste as text",
  ClipboardOffer.of([[flatRTFD, rtf, html, plainText], [webURL, plainText]]),
  equals: .nothing
)
check(
  "a type only the copying app declares pastes as text",
  ClipboardOffer.of([["com.example.private-notes", plainText]]),
  equals: .nothing
)
check(
  "an image is pasted from its best format",
  ClipboardOffer.of([[jpeg, png, heic]]),
  equals: .image(index: 0, candidates: [png, jpeg, heic])
)
check(
  "formats are tried in the order of the other platforms",
  ClipboardOffer.imageCandidates(among: [gif, jpeg, png]),
  equals: [png, jpeg, gif]
)
check(
  "an image next to the text it was copied with is pasted as the image",
  ClipboardOffer.of([[rtf, html, png, plainText]]),
  equals: .image(index: 0, candidates: [png])
)
check(
  "an image item next to a text item is pasted as the image",
  ClipboardOffer.of([[plainText], [jpeg]]),
  equals: .image(index: 1, candidates: [jpeg])
)
check(
  "several images are files",
  ClipboardOffer.of([[jpeg], [png, heic]]),
  equals: .files([.init(index: 0, type: jpeg), .init(index: 1, type: png)])
)
check(
  "a document is a file, even with a preview image",
  ClipboardOffer.of([[pdf, png]]),
  equals: .files([.init(index: 0, type: pdf)])
)
check(
  "a document is a file, even with its preview image first",
  ClipboardOffer.of([[png, pdf]]),
  equals: .files([.init(index: 0, type: pdf)])
)
check(
  "a file with its URL is the file",
  ClipboardOffer.of([[fileURL, pdf]]),
  equals: .files([.init(index: 0, type: pdf)])
)
check(
  "a file URL alone is a link",
  ClipboardOffer.of([[fileURL]]),
  equals: .nothing
)
check(
  "an image in a format that cannot be sent is a file",
  ClipboardOffer.of([[UTType.ico.identifier]]),
  equals: .files([.init(index: 0, type: UTType.ico.identifier)])
)

// MARK: Pasted images

func encoded(_ type: UTType, width: Int = 2, height: Int = 3, orientation: Int? = nil) -> Data {
  let context = CGContext(
    data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
    space: CGColorSpaceCreateDeviceRGB(),
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
  context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
  context.fill(CGRect(x: 0, y: 0, width: width, height: height))
  let data = NSMutableData()
  let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil)!
  let properties = orientation.map { [kCGImagePropertyOrientation: $0] as CFDictionary }
  CGImageDestinationAddImage(destination, context.makeImage()!, properties)
  precondition(CGImageDestinationFinalize(destination))
  return data as Data
}

func size(of data: Data) -> [Int] {
  let source = CGImageSourceCreateWithData(data as CFData, nil)!
  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as! [CFString: Any]
  return [
    properties[kCGImagePropertyPixelWidth] as! Int,
    properties[kCGImagePropertyPixelHeight] as! Int,
  ]
}

let pngData = encoded(.png)
let tiffData = encoded(.tiff, orientation: 6)

func reading(_ data: [String: Data?]) -> (String) -> Data? {
  { type in data[type] ?? nil }
}

check(
  "an image sent as it is keeps its bytes",
  PastedImage.choose([png], read: reading([png: pngData])),
  equals: .image(pngData, mimeType: "image/png")
)
switch PastedImage.choose([UTType.tiff.identifier], read: reading([UTType.tiff.identifier: tiffData])) {
case .image(let converted, let mimeType):
  check("a TIFF is converted to PNG", mimeType, equals: "image/png")
  check("the conversion turns the image upright", size(of: converted), equals: [3, 2])
default:
  check("a TIFF is converted", false, equals: true)
}
check(
  "the next format is tried when one has no data",
  PastedImage.choose([png, jpeg], read: reading([png: nil, jpeg: Data()])),
  equals: .failure("unreadable")
)
check(
  "a format that does not decode is skipped",
  PastedImage.choose([jpeg, png], read: reading([jpeg: Data("jpeg".utf8), png: pngData])),
  equals: .image(pngData, mimeType: "image/png")
)
check(
  "a truncated image does not decode",
  PastedImage.choose([png], read: reading([png: pngData.prefix(pngData.count / 2)])),
  equals: .failure("undecodable")
)
check(
  "the last failure is told",
  PastedImage.choose([png, jpeg], read: reading([png: Data("png".utf8), jpeg: nil])),
  equals: .failure("undecodable")
)
check(
  "nothing read is a declined paste",
  PastedImage.choose([png, jpeg], read: reading([:])),
  equals: .declined
)
var readTypes: [String] = []
_ = PastedImage.choose([png, jpeg]) { type in
  readTypes.append(type)
  return pngData
}
check("formats after the one taken are not read", readTypes, equals: [png])

// MARK: Copied images

let copied = CopiedImage.pasteboardItem(
  png: pngData, original: Data("gif".utf8), originalMimeType: "image/gif")
check("a copy offers the PNG and the original", Set(copied.keys), equals: [png, gif])
check(
  "the original keeps its bytes", copied[gif] as? Data, equals: Data("gif".utf8))
check(
  "a PNG is offered once",
  Set(
    CopiedImage.pasteboardItem(png: pngData, original: pngData, originalMimeType: "image/png")
      .keys),
  equals: [png]
)
check(
  "an original that is no image is left out",
  Set(
    CopiedImage.pasteboardItem(
      png: pngData, original: Data("x".utf8), originalMimeType: "application/pdf"
    ).keys),
  equals: [png]
)
check(
  "an empty or unnamed original is left out",
  [
    CopiedImage.pasteboardItem(png: pngData, original: Data(), originalMimeType: "image/gif"),
    CopiedImage.pasteboardItem(png: pngData, original: Data("x".utf8), originalMimeType: nil),
  ].map { Set($0.keys) },
  equals: [[png], [png]]
)

// MARK: Pasted files

check("separators and control characters", PastedFiles.safeName("a/b\\c\u{1}.txt"), equals: "a_b_c_.txt")
check("leading dots and spaces", PastedFiles.safeName("  ..hidden "), equals: "hidden")
check("no name", PastedFiles.safeName(nil), equals: "pasted")
let long = PastedFiles.safeName(String(repeating: "图", count: 100) + ".jpeg")
check("a long name is cut to 200 bytes", long.utf8.count <= 200, equals: true)
check("a long name keeps its extension", long.hasSuffix("图.jpeg"), equals: true)
check("a free name stays", PastedFiles.uniqueName("a.png", taken: ["b.png"]), equals: "a.png")
check(
  "a taken name is numbered",
  PastedFiles.uniqueName("a.png", taken: ["a.png", "a (2).png"]),
  equals: "a (3).png"
)
check(
  "a name without extension is numbered at its end",
  PastedFiles.uniqueName(".profile", taken: [".profile"]),
  equals: ".profile (2)"
)
check("an extension is added", PastedFiles.withExtension("Scan", "pdf"), equals: "Scan.pdf")
check("an extension is kept", PastedFiles.withExtension("Scan.PDF", "pdf"), equals: "Scan.PDF")
check("no extension to add", PastedFiles.withExtension("Scan", nil), equals: "Scan")

let root = FileManager.default.temporaryDirectory
  .appendingPathComponent("meteor-files-checks-\(UUID().uuidString)")
let pasted = PastedFiles(root: root)
let data = Data("data".utf8)
let paste = pasted.paste([
  (name: "a.txt", read: { data }),
  (name: "a.txt", read: { data }),
  (name: "gone.txt", read: { nil }),
  (name: "../up", read: { data }),
])
switch paste {
case .files(let folder, let paths, let failed):
  check(
    "copies of one name are numbered, and names are made safe",
    paths.map { URL(fileURLWithPath: $0).lastPathComponent },
    equals: ["a.txt", "a (2).txt", "_up"])
  check("each copy is in the paste's folder",
    paths.allSatisfy { URL(fileURLWithPath: $0).deletingLastPathComponent() == folder },
    equals: true)
  check("a copy has the data", try? Data(contentsOf: URL(fileURLWithPath: paths[1])), equals: data)
  check("an item without data is told", failed, equals: ["gone.txt"])
case .declined:
  check("a paste with data is no declined one", true, equals: false)
}
check(
  "a paste that read nothing is declined",
  pasted.paste([(name: "a", read: { nil }), (name: "b", read: { nil })]),
  equals: .declined)
let foldersAfterDecline = try! FileManager.default.contentsOfDirectory(atPath: root.path)
check("a declined paste leaves no folder", foldersAfterDecline.count, equals: 1)
pasted.clear()
check("clearing removes every paste", FileManager.default.fileExists(atPath: root.path), equals: false)

if failures > 0 {
  print("\(failures) checks failed")
  exit(1)
}
print("all checks passed")
