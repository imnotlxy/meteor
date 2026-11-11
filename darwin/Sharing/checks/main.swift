// Checks for what the share extension does before Flutter has the share,
// which `flutter test` cannot run. On a Mac, from darwin/Sharing:
//   swiftc ShareStaging.swift ShareItemLoader.swift ShareMedia.swift checks/main.swift \
//     -o /tmp/meteor-sharing-checks && /tmp/meteor-sharing-checks
import AVFoundation
import Foundation
import ImageIO
import UniformTypeIdentifiers

var failures = 0

func check(_ name: String, _ condition: Bool) {
  if !condition {
    failures += 1
    print("FAIL \(name)")
  }
}

func equal<T: Equatable>(_ name: String, _ actual: T, _ expected: T) {
  if actual != expected {
    failures += 1
    print("FAIL \(name): expected \(expected), got \(actual)")
  }
}

let fileManager = FileManager.default
let scratch = fileManager.temporaryDirectory.appendingPathComponent("meteor-sharing-checks-\(getpid())")
try? fileManager.removeItem(at: scratch)
try! fileManager.createDirectory(at: scratch, withIntermediateDirectories: true)
defer { try? fileManager.removeItem(at: scratch) }

func freshStaging(_ name: String) -> ShareStaging {
  ShareStaging(root: scratch.appendingPathComponent(name, isDirectory: true))
}

func source(_ name: String, _ contents: String) -> URL {
  let folder = scratch.appendingPathComponent("sources-\(UUID().uuidString)", isDirectory: true)
  try! fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
  let url = folder.appendingPathComponent(name)
  try! contents.write(to: url, atomically: false, encoding: .utf8)
  return url
}

func entries(_ staging: ShareStaging) -> Set<String> {
  Set((try? fileManager.contentsOfDirectory(atPath: staging.root.path)) ?? [])
}

/// Runs the main queue until [done] is set, as the loader reports there.
func waitFor(_ name: String, _ done: () -> Bool) {
  let deadline = Date().addingTimeInterval(10)
  while !done() && Date() < deadline {
    RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
  }
  check("\(name) completes", done())
}

// File names
equal("a path cannot leave the share's folder", SharedFileNames.safe("/../etc/passwd"), "_.._etc_passwd")
equal("leading dots go", SharedFileNames.safe("..hidden"), "hidden")
equal("backslashes and control characters are replaced", SharedFileNames.safe("a\\b\u{1}c\nd"), "a_b_c_d")
equal("an empty name gets one", SharedFileNames.safe(""), "shared")
equal("no name gets one", SharedFileNames.safe(nil), "shared")
equal("only dots get one", SharedFileNames.safe("..."), "shared")
let long = String(repeating: "长", count: 100) + ".jpeg"
let bounded = SharedFileNames.safe(long)
check("a long name is cut to 200 bytes", bounded.utf8.count <= 200 && bounded.utf8.count > 190)
check("a long name keeps its extension", bounded.hasSuffix("长.jpeg"))
let marked = SharedFileNames.safe("a.e" + String(repeating: "\u{0301}", count: 110))
check("an extension of many bytes is cut too", !marked.isEmpty && marked.utf8.count <= 200)
let allMarks = SharedFileNames.safe("e" + String(repeating: "\u{0301}", count: 110))
equal("one character of too many bytes gets a name", allMarks, "shared")
equal("a free name is kept", SharedFileNames.unique("a.png", taken: ["b.png"]), "a.png")
equal("a taken name is numbered", SharedFileNames.unique("a.png", taken: ["a.png"]), "a (2).png")
equal("numbers count on", SharedFileNames.unique("a.png", taken: ["a.png", "a (2).png"]), "a (3).png")
equal("a dot file is numbered at the end", SharedFileNames.unique(".a", taken: [".a"]), ".a (2)")
equal("a name without extension is numbered", SharedFileNames.unique("a", taken: ["a"]), "a (2)")

// A share being sent
do {
  let staging = freshStaging("draft")
  let draft = try! staging.begin()
  draft.addText("  hello  ")
  draft.addText("https://example.org")
  try! draft.addFile(copying: source("a.png", "png"), name: "a.png", mimeType: "image/png")
  try! draft.addFile(copying: source("a.png", "other"), name: "a.png", mimeType: nil)
  draft.addUnreadable()
  equal("its text is joined and trimmed", draft.text, "hello\nhttps://example.org")
  equal("its files are named apart", draft.files.map(\.name), ["a.png", "a (2).png"])
  let folder = staging.folderURL(draft.id).path
  equal("each file has a folder of its own", draft.files.map(\.path), ["\(folder)/0/a.png", "\(folder)/1/a (2).png"])
  equal("their sizes are recorded", draft.files.map(\.size), [3, 5])
  equal("the copies are complete", try? String(contentsOfFile: draft.files[1].path, encoding: .utf8), "other")
  staging.removeLeftBehind()
  equal("a share being sent is not taken for one left behind", entries(staging), [draft.id, "\(draft.id).lock"])

  draft.files[0].width = 4
  draft.files[0].height = 3
  draft.files[1].durationMillis = 1500
  draft.files[1].isAnimated = true
  draft.files[1].thumbnail = StagedThumbnail(path: "/t.jpg", mimeType: "image/jpeg", width: 2, height: 1)
  let actual = try! JSONSerialization.data(withJSONObject: draft.channelValue, options: [.sortedKeys])
  let expected = try! JSONSerialization.data(
    withJSONObject: [
      "id": draft.id,
      "text": "hello\nhttps://example.org",
      "unreadableCount": 1,
      "files": [
        ["path": "\(folder)/0/a.png", "name": "a.png", "mimeType": "image/png", "size": 3, "width": 4, "height": 3, "isAnimated": false],
        [
          "path": "\(folder)/1/a (2).png", "name": "a (2).png", "size": 5, "durationMillis": 1500, "isAnimated": true,
          "thumbnail": ["path": "/t.jpg", "mimeType": "image/jpeg", "width": 2, "height": 1],
        ],
      ],
    ] as [String: Any],
    options: [.sortedKeys]
  )
  equal("the channel value is what Dart reads", String(decoding: actual, as: UTF8.self), String(decoding: expected, as: UTF8.self))

  draft.discard()
  equal("discarding leaves nothing", entries(staging), [])
  draft.discard()
  equal("discarding twice is harmless", entries(staging), [])
}

// Failed copies
do {
  let staging = freshStaging("failures")
  let draft = try! staging.begin()
  let missing = scratch.appendingPathComponent("missing.png")
  check("a missing file fails", (try? draft.addFile(copying: missing, name: "a.png", mimeType: nil)) == nil)
  let folder = scratch.appendingPathComponent("a folder", isDirectory: true)
  try! fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
  try! "x".write(to: folder.appendingPathComponent("inside"), atomically: false, encoding: .utf8)
  check("a folder is not copied", (try? draft.addFile(copying: folder, name: nil, mimeType: nil)) == nil)
  let cutShort = source("cut.mov", "movie")
  check(
    "a copy cut short fails",
    (try? draft.addFile(copying: cutShort, name: "cut.mov", mimeType: nil) { _, target in
      try "half".write(to: target, atomically: false, encoding: .utf8)
      throw CocoaError(.fileWriteOutOfSpace)
    }) == nil
  )
  equal("failed copies leave nothing behind", (try? fileManager.contentsOfDirectory(atPath: staging.folderURL(draft.id).path)) ?? ["?"], [])
  equal("failed copies are no files of the share", draft.files, [])
}

// What a killed extension leaves behind
do {
  let staging = freshStaging("left behind")
  let sending = try! staging.begin()
  let killed = "0B8E3C55-0D7C-4C3B-8F41-6C8E2A1B9D00"
  try! fileManager.createDirectory(at: staging.folderURL(killed), withIntermediateDirectories: true)
  try! "half".write(to: staging.folderURL(killed).appendingPathComponent("half.mov"), atomically: false, encoding: .utf8)
  try! "".write(to: staging.lockURL(killed), atomically: false, encoding: .utf8)
  let lockless = "1B8E3C55-0D7C-4C3B-8F41-6C8E2A1B9D01"
  try! fileManager.createDirectory(at: staging.folderURL(lockless), withIntermediateDirectories: true)
  staging.removeLeftBehind()
  equal("only what killed extensions left is deleted", entries(staging), [sending.id, "\(sending.id).lock"])
}

// A share is given up when nothing holds it any more.
do {
  let staging = freshStaging("dropped")
  var draft: ShareDraft? = try! staging.begin()
  try! draft!.addFile(copying: source("a.png", "png"), name: nil, mimeType: nil)
  draft = nil
  equal("a draft let go deletes its files", entries(staging), [])
}

// Loading what the share sheet passes
func load(
  _ name: String,
  _ providers: [NSItemProvider],
  text: String? = nil,
  staging: ShareStaging
) -> ShareDraft {
  let item = NSExtensionItem()
  item.attributedContentText = text.map(NSAttributedString.init(string:))
  item.attachments = providers
  let draft = try! staging.begin()
  var isLoaded = false
  ShareItemLoader.load([item], into: draft) { isLoaded = true }
  waitFor(name) { isLoaded }
  return draft
}

/// A photo as Photos shares it: data under a name without its extension.
func photoProvider(_ contents: String) -> NSItemProvider {
  let provider = NSItemProvider()
  provider.suggestedName = "IMG_0002"
  provider.registerFileRepresentation(forTypeIdentifier: UTType.jpeg.identifier, visibility: .all) { completion in
    completion(source("whatever.jpeg", contents), false, nil)
    return nil
  }
  return provider
}

do {
  let staging = freshStaging("loader")
  let photo = source("IMG_0001.png", "png")
  let notes = source("notes.txt", "a file of text")
  let folder = scratch.appendingPathComponent("folder", isDirectory: true)
  try! fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
  let draft = load(
    "a mixed share",
    [
      NSItemProvider(object: "shared text" as NSString),
      NSItemProvider(object: URL(string: "https://example.org/a")! as NSURL),
      NSItemProvider(contentsOf: photo)!,
      NSItemProvider(contentsOf: notes)!,
      NSItemProvider(contentsOf: photo)!,
      photoProvider("jpeg"),
      NSItemProvider(object: folder as NSURL),
      NSItemProvider(object: scratch.appendingPathComponent("gone.png") as NSURL),
    ],
    staging: staging
  )
  equal("texts and links are joined", draft.text, "shared text\nhttps://example.org/a")
  equal("files are copied in order and named apart", draft.files.map(\.name), ["IMG_0001.png", "notes.txt", "IMG_0001 (2).png", "IMG_0002.jpeg"])
  equal("their types are known", draft.files.map(\.mimeType), ["image/png", "text/plain", "image/png", "image/jpeg"])
  equal("a folder and a file that is gone are unreadable", draft.unreadableCount, 2)
  check("the photo was copied", (try? Data(contentsOf: URL(fileURLWithPath: draft.files[0].path))) == Data("png".utf8))
}

do {
  let draft = load(
    "a share of blank text",
    [NSItemProvider(object: "  \n" as NSString)],
    staging: freshStaging("blank")
  )
  equal("blank text is no text", draft.text, nil)
  check("blank text is not in the channel value", draft.channelValue["text"] == nil)
}

do {
  let draft = load(
    "a captioned photo",
    [NSItemProvider(contentsOf: source("IMG_0003.png", "png"))!],
    text: "the caption",
    staging: freshStaging("captioned")
  )
  equal("a captioned photo keeps its caption", draft.text, "the caption")
  equal("and the photo", draft.files.map(\.name), ["IMG_0003.png"])
}

do {
  let draft = load(
    "a titled link",
    [NSItemProvider(object: URL(string: "https://example.org/a")! as NSURL)],
    text: "A page",
    staging: freshStaging("titled-link")
  )
  equal("a link keeps its title", draft.text, "A page\nhttps://example.org/a")
}

do {
  let draft = load(
    "text that is also an attachment",
    [NSItemProvider(object: "said once" as NSString)],
    text: "said once\n",
    staging: freshStaging("text-twice")
  )
  equal("text given twice is kept once", draft.text, "said once")
}

do {
  let draft = load(
    "text with an unreadable attachment",
    [NSItemProvider(object: scratch.appendingPathComponent("gone.png") as NSURL)],
    text: "still here",
    staging: freshStaging("text-survives")
  )
  equal("the text is there without the attachment", draft.text, "still here")
  equal("the attachment is counted", draft.unreadableCount, 1)
}

// Pictures and videos
func picture(_ name: String, type: UTType, width: Int, height: Int, alpha: Bool = false, orientation: Int? = nil, frames: Int = 1, gps: Bool = false) -> URL {
  let folder = scratch.appendingPathComponent("pictures-\(UUID().uuidString)", isDirectory: true)
  try! fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
  let url = folder.appendingPathComponent(name)
  let context = CGContext(
    data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
    space: CGColorSpaceCreateDeviceRGB(),
    bitmapInfo: (alpha ? CGImageAlphaInfo.premultipliedLast : CGImageAlphaInfo.noneSkipLast).rawValue)!
  context.setFillColor(red: 0.2, green: 0.5, blue: 0.8, alpha: alpha ? 0.5 : 1)
  context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
  let image = context.makeImage()!
  let destination = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, frames, nil)!
  var properties: [CFString: Any] = [:]
  properties[kCGImagePropertyOrientation] = orientation
  if gps {
    properties[kCGImagePropertyGPSDictionary] = [
      kCGImagePropertyGPSLatitude: 48.2, kCGImagePropertyGPSLatitudeRef: "N",
      kCGImagePropertyGPSLongitude: 16.4, kCGImagePropertyGPSLongitudeRef: "E",
    ]
  }
  for _ in 0..<frames {
    CGImageDestinationAddImage(destination, image, properties as CFDictionary)
  }
  check("\(name) is written", CGImageDestinationFinalize(destination))
  return url
}

/// A draft deletes its files once it is let go.
var describedDrafts: [ShareDraft] = []

func described(_ url: URL, mimeType: String?) -> (StagedFile, ShareDraft) {
  let draft = try! freshStaging("media-\(UUID().uuidString)").begin()
  describedDrafts.append(draft)
  try! draft.addFile(copying: url, name: nil, mimeType: mimeType)
  var isDescribed = false
  Task {
    await ShareMedia.describe(draft)
    isDescribed = true
  }
  waitFor("describing \(url.lastPathComponent)") { isDescribed }
  return (draft.files[0], draft)
}

func pixelSize(_ path: String) -> [Int] {
  guard
    let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
    let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
  else {
    return []
  }
  return [image.width, image.height]
}

func orientation(_ path: String) -> Int? {
  let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil)
  let properties = source.flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) } as? [CFString: Any]
  return properties?[kCGImagePropertyOrientation] as? Int
}

func gps(_ path: String) -> Bool {
  let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil)
  let properties = source.flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) } as? [CFString: Any]
  return properties?[kCGImagePropertyGPSDictionary] != nil
}

do {
  let megapixels12 = ShareMedia.plan(type: .jpeg, width: 4032, height: 3024, frames: 1)
  equal("a photo is halved, which is read a row at a time", megapixels12, .rewritten(longSide: 2016))
  equal("an odd side is halved downwards", ShareMedia.plan(type: .jpeg, width: 3024, height: 4031, frames: 1), .rewritten(longSide: 2015))
  equal("48 megapixels are quartered", ShareMedia.plan(type: .jpeg, width: 8064, height: 6048, frames: 1), .rewritten(longSide: 2016))
  equal("a JPEG that fits keeps its size", ShareMedia.plan(type: .jpeg, width: 2560, height: 100, frames: 1), .rewritten(longSide: 2560))
  equal("an eighth is the least", ShareMedia.plan(type: .jpeg, width: 20480, height: 100, frames: 1), .rewritten(longSide: 2560))
  equal("beyond it a JPEG is a file", ShareMedia.plan(type: .jpeg, width: 20488, height: 100, frames: 1), .file)
  equal("HEIF is scaled to the most", ShareMedia.plan(type: .heic, width: 8064, height: 6048, frames: 1), .rewritten(longSide: 2560))
  equal("and never enlarged", ShareMedia.plan(type: .heic, width: 400, height: 300, frames: 1), .rewritten(longSide: 400))
  equal("more than was measured is a file", ShareMedia.plan(type: .heic, width: 10000, height: 6000, frames: 1), .file)
  equal("a screenshot goes as it is", ShareMedia.plan(type: .png, width: 2796, height: 1290, frames: 1), .asItIs)
  equal("a huge PNG is a file", ShareMedia.plan(type: .png, width: 5121, height: 100, frames: 1), .file)
  equal("a GIF that fits the memory goes as it is", ShareMedia.plan(type: .gif, width: 1920, height: 1080, frames: 1), .asItIs)
  equal("a moving one too", ShareMedia.plan(type: .gif, width: 1280, height: 720, frames: 150), .asItIs)
  equal("a GIF that does not is a file", ShareMedia.plan(type: .gif, width: 4000, height: 3000, frames: 6), .file)
  equal("so is such a WebP", ShareMedia.plan(type: .webP, width: 4000, height: 3000, frames: 1), .file)
  equal("a moving picture chats do not show is a file", ShareMedia.plan(type: .heic, width: 100, height: 100, frames: 2), .file)
  equal("so is a kind nothing was measured of", ShareMedia.plan(type: .tiff, width: 40, height: 30, frames: 1), .file)
  equal("and one without a size", ShareMedia.plan(type: .jpeg, width: 0, height: 30, frames: 1), .file)
  equal("or of a size beyond counting", ShareMedia.plan(type: .gif, width: Int.max, height: Int.max, frames: 1), .file)
}

do {
  let original = picture("small.jpg", type: .jpeg, width: 40, height: 30, gps: true)
  check("the original says where it was taken", gps(original.path))
  let (file, draft) = described(original, mimeType: "image/jpeg")
  equal("a small picture is measured", [file.width, file.height], [40, 30])
  equal("and keeps its name", file.name, "small.jpg")
  equal("and its pixels", pixelSize(file.path), [40, 30])
  check("but not where it was taken", !gps(file.path))
  equal("its small copy is no larger", [file.thumbnail?.width, file.thumbnail?.height], [40, 30])
  equal("nor its preview", file.previewPath.map(pixelSize), [40, 30])
  check("it does not move", !file.isAnimated)
  let sent = (draft.channelValue["files"] as? [[String: Any]])?.first
  equal("the preview is told to the sheet", sent?["previewPath"] as? String, file.previewPath)
  equal("and that it stands still", sent?["isAnimated"] as? Bool, false)
}

do {
  let (file, _) = described(picture("turned.jpg", type: .jpeg, width: 40, height: 30, orientation: 6), mimeType: "image/jpeg")
  equal("a picture turned by its orientation is measured as shown", [file.width, file.height], [30, 40])
  equal("its small copy is stored as shown", file.thumbnail.map { pixelSize($0.path) }, [30, 40])
}

do {
  let original = picture("large.jpg", type: .jpeg, width: 5120, height: 1280, orientation: 6)
  let (file, _) = described(original, mimeType: "image/jpeg")
  equal("a large picture is made smaller", [file.width, file.height], [640, 2560])
  equal("the copy has these pixels, turned as the original", pixelSize(file.path), [2560, 640])
  equal("and says so", orientation(file.path), 6)
  equal("it stays a JPEG", [file.name, file.mimeType], ["large.jpg", "image/jpeg"])
  equal("the small copy is the way up it is shown", file.thumbnail.map { pixelSize($0.path) }, [200, 800])
  equal("and so is the preview", file.previewPath.map(pixelSize), [64, 256])
  equal("its size is the copy's", file.size, ShareDraft.size(of: URL(fileURLWithPath: file.path)))
  let root = URL(fileURLWithPath: file.path).deletingLastPathComponent().deletingLastPathComponent()
  equal("the original copy is gone", (try? fileManager.contentsOfDirectory(atPath: root.path)) ?? [], ["1"])
}

do {
  let (file, _) = described(picture("photo.heic", type: .heic, width: 3000, height: 100), mimeType: "image/heic")
  equal("a picture chats do not show becomes a JPEG", [file.name, file.mimeType], ["photo.jpeg", "image/jpeg"])
  equal("no larger than the most", pixelSize(file.path), [2560, 86])
  equal("measured", [file.width, file.height], [2560, 86])
}

do {
  let original = picture("shot.png", type: .png, width: 3000, height: 100, alpha: true)
  let (file, draft) = described(original, mimeType: "image/png")
  equal("a PNG is sent as it is", [file.name, file.mimeType], ["shot.png", "image/png"])
  equal("in its first folder", file.path, draft.files[0].path)
  equal("with all its pixels", [file.width, file.height], [3000, 100])
  equal("its small copy is one to see through", file.thumbnail?.mimeType, "image/png")
  equal("of the size of a small copy", [file.thumbnail?.width, file.thumbnail?.height], [800, 27])
}

do {
  let (file, _) = described(picture("scan.tiff", type: .tiff, width: 40, height: 30), mimeType: "image/tiff")
  equal("a picture of a kind nothing is known of stays a file", [file.name, file.mimeType], ["scan.tiff", "image/tiff"])
  equal("without a size", [file.width, file.height], [nil, nil])
  check("or a small copy", file.thumbnail == nil && file.previewPath == nil)
}

do {
  let (file, draft) = described(picture("moving.gif", type: .gif, width: 300, height: 20, frames: 2), mimeType: "image/gif")
  equal("a moving picture is sent as it is", [file.name, file.mimeType], ["moving.gif", "image/gif"])
  equal("but measured", [file.width, file.height], [300, 20])
  check("and known to move", file.isAnimated)
  equal("its small copy stands still", file.thumbnail.map { pixelSize($0.path) }, [300, 20])
  let sent = (draft.channelValue["files"] as? [[String: Any]])?.first
  equal("the sheet is told that it moves", sent?["isAnimated"] as? Bool, true)
}

do {
  let (file, _) = described(picture("huge.gif", type: .gif, width: 4000, height: 3000, frames: 2), mimeType: "image/gif")
  equal("a moving picture too large to read stays a file", file.name, "huge.gif")
  equal("without a size", [file.width, file.height], [nil, nil])
  check("without a small copy", file.thumbnail == nil && file.previewPath == nil)
}

do {
  let (file, _) = described(source("broken.png", "no picture"), mimeType: "image/png")
  equal("what is no picture stays a file", [file.name, file.mimeType], ["broken.png", "image/png"])
  equal("without a size", [file.width, file.height], [nil, nil])
}

do {
  let (file, _) = described(source("notes.txt", "text"), mimeType: "text/plain")
  equal("other files are left alone", file.width, nil)
}

func movie(
  _ name: String, width: Int, height: Int, seconds: Int, transform: CGAffineTransform = .identity
) -> URL {
  let folder = scratch.appendingPathComponent("movies-\(UUID().uuidString)", isDirectory: true)
  try! fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
  let url = folder.appendingPathComponent(name)
  let writer = try! AVAssetWriter(outputURL: url, fileType: .mp4)
  let input = AVAssetWriterInput(
    mediaType: .video,
    outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height])
  let adaptor = AVAssetWriterInputPixelBufferAdaptor(
    assetWriterInput: input,
    sourcePixelBufferAttributes: [
      kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
      kCVPixelBufferWidthKey as String: width,
      kCVPixelBufferHeightKey as String: height,
    ])
  input.transform = transform
  writer.add(input)
  writer.startWriting()
  writer.startSession(atSourceTime: .zero)
  for frame in 0...(seconds * 10) {
    var buffer: CVPixelBuffer?
    CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32ARGB, nil, &buffer)
    while !input.isReadyForMoreMediaData {
      RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
    }
    adaptor.append(buffer!, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 10))
  }
  input.markAsFinished()
  writer.endSession(atSourceTime: CMTime(value: CMTimeValue(seconds * 10), timescale: 10))
  var isWritten = false
  writer.finishWriting { isWritten = true }
  waitFor("writing \(name)") { isWritten }
  return url
}

do {
  let (file, _) = described(movie("clip.mp4", width: 1600, height: 900, seconds: 2), mimeType: "video/mp4")
  equal("a video is measured", [file.width, file.height], [1600, 900])
  equal("and timed", file.durationMillis, 2000)
  equal("it is sent as it is", file.name, "clip.mp4")
  equal("its still is a JPEG", file.thumbnail?.mimeType, "image/jpeg")
  equal("no larger than 800", [file.thumbnail?.width, file.thumbnail?.height], [800, 450])
  equal("with these pixels", file.thumbnail.map { pixelSize($0.path) }, [800, 450])
}

do {
  let filmedUpright = movie(
    "upright.mp4", width: 1600, height: 900, seconds: 1,
    transform: CGAffineTransform(rotationAngle: .pi / 2))
  let (file, _) = described(filmedUpright, mimeType: "video/mp4")
  equal("a turned video is measured the way up it is shown", [file.width, file.height], [900, 1600])
  equal("so is its still", file.thumbnail.map { pixelSize($0.path) }, [450, 800])
}

do {
  let (file, _) = described(source("broken.mp4", "no video"), mimeType: "video/mp4")
  equal("what is no video stays a file", [file.width, file.durationMillis], [nil, nil])
  check("without a still", file.thumbnail == nil)
}

// Names a case-insensitive volume takes for one, as the volumes of a Mac or
// an iPhone are.
do {
  let image = scratch.appendingPathComponent("case-insensitive.dmg")
  let volume = scratch.appendingPathComponent("case-insensitive", isDirectory: true)
  func hdiutil(_ arguments: [String]) -> Bool {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
    process.arguments = arguments
    process.standardOutput = FileHandle.nullDevice
    try? process.run()
    process.waitUntilExit()
    return process.terminationStatus == 0
  }
  let attached =
    hdiutil(["create", "-quiet", "-size", "8m", "-fs", "APFS", "-volname", "MeteorChecks", image.path])
    && hdiutil(["attach", "-quiet", "-nobrowse", "-mountpoint", volume.path, image.path])
  check("a case-insensitive volume is attached", attached)
  if attached {
    defer { _ = hdiutil(["detach", "-quiet", "-force", volume.path]) }
    let caseSensitive = try? volume.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames
    equal("the volume is case-insensitive", caseSensitive, false)
    let staging = ShareStaging(root: volume.appendingPathComponent("staging", isDirectory: true))
    let draft = try! staging.begin()
    check("a.png is copied", (try? draft.addFile(copying: source("a.png", "lower"), name: nil, mimeType: nil)) != nil)
    check("A.png is copied", (try? draft.addFile(copying: source("A.png", "upper"), name: nil, mimeType: nil)) != nil)
    equal("both keep their names", draft.files.map(\.name), ["a.png", "A.png"])
    equal(
      "both copies are complete",
      draft.files.map { try? String(contentsOfFile: $0.path, encoding: .utf8) },
      ["lower", "upper"]
    )
    draft.discard()
  }
}

if failures > 0 {
  print("\(failures) failed")
  exit(1)
}
print("all passed")
