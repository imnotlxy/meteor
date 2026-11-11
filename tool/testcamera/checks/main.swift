// Checks of the test camera that need neither the installed extension nor a
// camera permission: the extension's handling of commands, clients and device
// failures, how the command line reads its progress, and that rendered frames
// decode. Run through checks/run.sh. `checks qr TEXT FILE` writes a QR code PNG
// for the acceptance run.

import CoreImage
import Foundation

var failures = 0

func check(_ condition: @autoclosure () -> Bool, _ what: String, line: Int = #line) {
    if !condition() {
        failures += 1
        print("FAIL line \(line): \(what)")
    }
}

func qrPNG(_ text: String) -> Data {
    let filter = CIFilter(name: "CIQRCodeGenerator")!
    filter.setValue(Data(text.utf8), forKey: "inputMessage")
    let image = filter.outputImage!.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
    return CIContext().pngRepresentation(of: image, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)!
}

if CommandLine.arguments.count == 4, CommandLine.arguments[1] == "qr" {
    try qrPNG(CommandLine.arguments[2]).write(to: URL(fileURLWithPath: CommandLine.arguments[3]))
    exit(0)
}

struct BackendFailure: Error, CustomStringConvertible {
    let description: String
}

final class FakeDevice {
    let width: Int
    let height: Int
    init(width: Int, height: Int) { self.width = width; self.height = height }
}

final class FakeBackend: CameraBackend {
    var added: [FakeDevice] = []
    var framesOn: FakeDevice?
    var failMake = false
    var failAdd = false
    var failRemove = false
    var notifications = 0

    func makeDevice(width: Int, height: Int) throws -> FakeDevice {
        if failMake { throw BackendFailure(description: "no stream") }
        return FakeDevice(width: width, height: height)
    }

    func add(_ device: FakeDevice) throws {
        if failAdd { throw BackendFailure(description: "add refused") }
        added.append(device)
    }

    func remove(_ device: FakeDevice) throws {
        if failRemove { throw BackendFailure(description: "remove refused") }
        added.removeAll { $0 === device }
    }

    func startFrames(on device: FakeDevice) { framesOn = device }
    func stopFrames() { framesOn = nil }
    func stateChanged() { notifications += 1 }
}

func started() -> (FakeBackend, CameraModel<FakeBackend>) {
    let backend = FakeBackend()
    let model = CameraModel(backend: backend)
    model.start()
    return (backend, model)
}

func command(_ id: String, connected: Bool? = nil, size: (Int, Int)? = nil, animate: Bool? = nil, image: String? = nil) -> TestCameraCommand {
    TestCameraCommand(id: id, connected: connected, width: size?.0, height: size?.1, animate: animate, image: image)
}

func rejects(_ model: CameraModel<FakeBackend>, _ command: TestCameraCommand) -> Bool {
    (try? model.apply(command)) == nil
}

// Clients start and stop capture independently.
do {
    let (backend, model) = started()
    let device = backend.added[0]
    model.streamStarted(on: device)
    model.streamStarted(on: device)
    check(backend.framesOn === device && model.streamStarts == 2, "two clients capture")
    model.streamStopped(on: device)
    check(backend.framesOn === device && model.streamStarts == 1, "one client stopping leaves the other capturing")
    model.streamStopped(on: device)
    check(backend.framesOn == nil && model.streamStarts == 0, "capture stops with the last client")
    model.streamStopped(on: device)
    check(model.streamStarts == 0, "an unmatched stop counts nothing")
    model.streamStarted(on: device)
    check(backend.framesOn === device && model.streamStarts == 1, "capture starts again")
}

// A device that left the system stops capture, and its clients count no more.
do {
    let (backend, model) = started()
    let old = backend.added[0]
    model.streamStarted(on: old)
    try model.apply(command("resize", size: (640, 480)))
    let new = backend.added[0]
    check(backend.added.count == 1 && new !== old && new.width == 640, "a resize replaces the device")
    check(backend.framesOn == nil && model.streamStarts == 0, "removing the device stops its capture")
    model.streamStopped(on: old)
    model.streamStarted(on: old)
    check(backend.framesOn == nil && model.streamStarts == 0, "the old device's calls are ignored")
    model.streamStarted(on: new)
    check(backend.framesOn === new && model.streamStarts == 1, "the new device captures")
    model.streamStopped(on: old)
    check(backend.framesOn === new && model.streamStarts == 1, "a late stop of the old device leaves the new one capturing")
}

// A failed removal changes nothing and keeps the device for another try.
do {
    let (backend, model) = started()
    let device = backend.added[0]
    model.streamStarted(on: device)
    backend.failRemove = true
    check(rejects(model, command("off", connected: false)), "a failed removal fails the command")
    check(model.state.connected && model.state.failedID == "off" && model.state.appliedID == nil, "nothing is applied")
    check(model.state.error?.contains("remove refused") == true, "the original reason is reported")
    check(model.state.result(for: "off")?.error != nil, "the result records the failure")
    check(model.device === device && backend.framesOn === device && model.streamStarts == 1, "the device and its capture stay")
    check(rejects(model, command("big", size: (640, 480))) && model.state.width == 1280, "a failed resize keeps the size")
    backend.failRemove = false
    try model.apply(command("off2", connected: false))
    check(backend.added.isEmpty && !model.state.connected && model.state.appliedID == "off2", "removing again works")
}

// A failed addition reports the camera as it is.
do {
    let (backend, model) = started()
    backend.failAdd = true
    check(rejects(model, command("resize", size: (640, 480), animate: false)), "a failed addition fails the command")
    check(!model.state.connected && backend.added.isEmpty && model.device == nil, "the camera shows as disconnected")
    check(model.state.width == 1280 && model.state.animate, "the configuration stays")
    check(model.state.failedID == "resize" && model.state.error?.contains("add refused") == true, "the original reason is reported")
    backend.failAdd = false
    backend.failMake = true
    check(rejects(model, command("connect", connected: true)), "a device whose stream fails is not added")
    check(model.state.error?.contains("no stream") == true && backend.added.isEmpty, "the stream failure is reported")
    backend.failMake = false
    try model.apply(command("connect2", connected: true))
    check(model.state.connected && backend.added.count == 1, "connecting again works")
}

do {
    let backend = FakeBackend()
    backend.failAdd = true
    let model = CameraModel(backend: backend)
    model.start()
    check(!model.state.connected && model.state.error?.contains("add refused") == true, "a failure at start is reported")
}

// Every command keeps its own result, and learns which later command replaced it.
do {
    let (backend, model) = started()
    let device = backend.added[0]
    try model.apply(command("a", animate: false))
    try model.apply(command("b", animate: true))
    check(model.state.result(for: "a")?.error == nil && model.state.result(for: "b")?.error == nil, "both are applied")
    check(model.state.result(for: "a")?.supersededBy == "b" && model.state.result(for: "b")?.supersededBy == nil, "b replaces a")
    _ = rejects(model, command("bad", image: "not an image"))
    check(model.state.result(for: "b")?.supersededBy == nil, "a refused command replaces nothing")
    check(model.state.appliedID == "b" && model.state.failedID == "bad", "the last ones are kept")
    model.streamStarted(on: device)
    model.frameSent()
    check(model.state.result(for: "b")?.framed == true && model.state.result(for: "a")?.framed == false, "the frame carries b")
    check(model.state.result(for: "a")?.frameProgress == .superseded(by: "b"), "a waits for a frame in vain")
    check(model.state.result(for: "b")?.frameProgress == .done, "b has its frame")
    for index in 0..<(TestCameraState.keptResults + 5) {
        try model.apply(command("many\(index)"))
    }
    check(model.state.results.count == TestCameraState.keptResults && model.state.result(for: "a") == nil, "results are bounded")
}

// What the command line makes of a result.
do {
    let (backend, model) = started()
    _ = backend
    let connected = TestCamera.deviceID(width: 1280, height: 720).uuidString
    try model.apply(command("a", animate: false))
    let a = model.state.result(for: "a")!
    check(a.deviceProgress(devices: [], current: model.state) == .waiting, "a waits for the device")
    check(a.deviceProgress(devices: [connected], current: model.state) == .done, "a sees the device")
    try model.apply(command("b", animate: true))
    let replaced = model.state.result(for: "a")!
    check(replaced.deviceProgress(devices: [], current: model.state) == .waiting, "a later command that keeps the device does not end the wait")
    try model.apply(command("c", connected: false))
    let gone = model.state.result(for: "a")!
    check(gone.deviceProgress(devices: [], current: model.state) == .superseded(by: "c"), "a later disconnect ends the wait")
    check(model.state.result(for: "c")!.deviceProgress(devices: [], current: model.state) == .done, "c sees no device")
    _ = rejects(model, command("bad", size: (1, 1)))
    if case .rejected = model.state.result(for: "bad")!.deviceProgress(devices: [], current: model.state) {} else {
        check(false, "a refused command reports its reason")
    }
}

// Frames show the picture, upright, at every size.
for (width, height, animate) in [(1280, 720, true), (720, 1280, true), (640, 480, false), (1920, 1080, false)] {
    let (backend, model) = started()
    let payload = "meteor-check-\(width)x\(height)"
    try model.apply(command("show", size: (width, height), animate: animate, image: qrPNG(payload).base64EncodedString()))
    guard let renderer = FrameRenderer(width: width, height: height, image: model.image, animate: animate),
          let first = renderer.frame(index: 0), let second = renderer.frame(index: 5)
    else {
        check(false, "renders \(width)x\(height)")
        continue
    }
    check(CVPixelBufferGetWidth(first) == width && CVPixelBufferGetHeight(first) == height, "frame size \(width)x\(height)")
    let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])!
    let decoded = detector.features(in: CIImage(cvPixelBuffer: first)).compactMap { ($0 as? CIQRCodeFeature)?.messageString }
    check(decoded == [payload], "\(width)x\(height) decodes, got \(decoded)")
    check(animate == (first !== second), "\(width)x\(height): \(animate ? "animated frames differ" : "a still picture reuses its buffer")")
    _ = backend
}

do {
    guard let renderer = FrameRenderer(width: 1280, height: 720, image: nil, animate: false),
          let frame = renderer.frame(index: 0)
    else { fatalError("renders the pattern") }
    CVPixelBufferLockBaseAddress(frame, .readOnly)
    let row = CVPixelBufferGetBaseAddress(frame)!.assumingMemoryBound(to: UInt32.self)
    check(row[0] != row[Int(max(8, 720 / 12))], "the pattern alternates")
    CVPixelBufferUnlockBaseAddress(frame, .readOnly)
}

print(failures == 0 ? "all checks passed" : "\(failures) checks failed")
exit(failures == 0 ? 0 : 1)
