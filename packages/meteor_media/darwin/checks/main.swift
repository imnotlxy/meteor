// Checks for the QR camera's Flutter-free logic, which `flutter test` cannot
// run. On a Mac, from packages/meteor_media/darwin:
//   S=meteor_media/Sources/meteor_media
//   swiftc $S/QrCameraProblem.swift $S/QrCameraChoice.swift \
//     $S/PreviewOrientation.swift $S/ScanProgress.swift $S/ScanFrames.swift \
//     $S/CameraAccess.swift $S/SensorConnection.swift $S/CameraInput.swift \
//     checks/main.swift \
//     -o /tmp/meteor-media-checks \
//     && /tmp/meteor-media-checks
// The iOS-only checks run on a booted simulator: build the same files with
// `xcrun --sdk iphonesimulator swiftc -target arm64-apple-ios26.0-simulator`
// and run the result with `xcrun simctl spawn booted`.
import AVFoundation
import Foundation

var failures = 0

func check<T: Equatable>(_ name: String, _ got: T, equals expected: T) {
  if got != expected {
    failures += 1
    print("FAIL \(name): got \(got), expected \(expected)")
  }
}

// MARK: Choosing cameras

func camera(_ facing: CameraFacing, builtIn: Bool = true, _ id: String) -> CameraCandidate {
  CameraCandidate(facing: facing, isBuiltIn: builtIn, uniqueID: id)
}

check(
  "a phone offers the camera facing away first, then the one facing the user",
  QrCameraChoice.among([camera(.front, "f"), camera(.back, "b")]),
  equals: [
    QrCameraChoice(index: 1, name: "back", facesUser: false),
    QrCameraChoice(index: 0, name: "front", facesUser: true),
  ]
)
check(
  "only the first camera of a side is offered",
  QrCameraChoice.among([camera(.back, "b1"), camera(.back, "b2")]).map(\.index),
  equals: [0]
)
check(
  "cameras plugged in follow, named by their id, not mirrored",
  QrCameraChoice.among([camera(.unknown, builtIn: false, "usb"), camera(.back, "b")]),
  equals: [
    QrCameraChoice(index: 1, name: "back", facesUser: false),
    QrCameraChoice(index: 0, name: "usb", facesUser: false),
  ]
)
check(
  "a Mac's own camera faces the user whatever position it reports",
  QrCameraChoice.among([camera(.unknown, "mac")]),
  equals: [QrCameraChoice(index: 0, name: "mac", facesUser: true)]
)
check(
  "the camera the system prefers comes first",
  QrCameraChoice.among(
    [camera(.unknown, "mac"), camera(.unknown, builtIn: false, "iphone")],
    preferred: "iphone"
  ).map(\.name),
  equals: ["iphone", "mac"]
)
check(
  "a preferred camera that is not offered changes nothing",
  QrCameraChoice.among([camera(.back, "b1"), camera(.back, "b2")], preferred: "b2").map(\.name),
  equals: ["back"]
)
check("no cameras, no choices", QrCameraChoice.among([]), equals: [])

// MARK: Turning the preview

func orientation(_ degrees: Double, facesUser: Bool = false) -> PreviewOrientation {
  PreviewOrientation.of(
    bufferWidth: 1280,
    bufferHeight: 720,
    rotationDegrees: degrees,
    facesUser: facesUser
  )
}

check(
  "a sensor lying level needs no turn",
  orientation(0),
  equals: PreviewOrientation(width: 1280, height: 720, quarterTurns: 0, mirrored: false)
)
check(
  "a portrait display turns the picture once and makes it tall",
  orientation(90),
  equals: PreviewOrientation(width: 720, height: 1280, quarterTurns: 1, mirrored: false)
)
check(
  "upside down keeps the shape",
  orientation(180),
  equals: PreviewOrientation(width: 1280, height: 720, quarterTurns: 2, mirrored: false)
)
check(
  "three quarters turn the other way round",
  orientation(270),
  equals: PreviewOrientation(width: 720, height: 1280, quarterTurns: 3, mirrored: false)
)
check("a full turn is none", orientation(360).quarterTurns, equals: 0)
check("a turn back is three forward", orientation(-90).quarterTurns, equals: 3)
check("an angle a little off is the nearest quarter", orientation(89.9).quarterTurns, equals: 1)
check("a camera facing the user is mirrored", orientation(90, facesUser: true).mirrored, equals: true)

// MARK: Reporting progress

var events: [ScanEvent] = []
func progress(facesUser: Bool = false) -> ScanProgress {
  events = []
  return ScanProgress(facesUser: facesUser) { events.append($0) }
}

let portrait = PreviewOrientation(width: 720, height: 1280, quarterTurns: 1, mirrored: false)
let landscape = PreviewOrientation(width: 1280, height: 720, quarterTurns: 0, mirrored: false)

var scan = progress()
scan.rotated(90)
check("no start before a frame arrived", events, equals: [])
scan.frameArrived(width: 1280, height: 720)
check("a frame and a turn start the preview", events, equals: [.started(portrait)])

scan = progress()
scan.frameArrived(width: 1280, height: 720)
check("no start before the turn is known", events, equals: [])
scan.rotated(90)
check("the turn arriving last starts it too", events, equals: [.started(portrait)])
scan.rotated(90)
check("the same turn again is not reported", events.count, equals: 1)
scan.rotated(0)
check("a new turn is reported", events, equals: [.started(portrait), .started(landscape)])
scan.frameArrived(width: 640, height: 480)
check("only the first frame's size counts", events.count, equals: 2)

scan = progress(facesUser: true)
scan.frameArrived(width: 1280, height: 720)
scan.rotated(0)
check(
  "a camera facing the user starts mirrored",
  events,
  equals: [.started(PreviewOrientation(width: 1280, height: 720, quarterTurns: 0, mirrored: true))]
)

scan = progress()
scan.fail(.busy)
scan.fail(.failed)
scan.frameArrived(width: 1280, height: 720)
scan.rotated(90)
check("a failure is told once, and nothing after it", events, equals: [.failed(.busy)])

scan = progress()
scan.frameArrived(width: 1280, height: 720)
scan.close()
scan.rotated(90)
scan.fail(.busy)
check("nothing is told once closed", events, equals: [])

// MARK: Holding the decoder

final class FakeDecoder: QrFrameDecoder {
  var log: [String] = []
  var whileOffering: () -> Void = {}

  func offer(_ plane: LumaPlane) {
    whileOffering()
    log.append("offer \(plane.width)x\(plane.height)/\(plane.stride)")
  }

  func release() {
    log.append("release")
  }
}

let pixels = UnsafeMutableRawPointer.allocate(byteCount: 64, alignment: 1)
let luma = LumaPlane(base: UnsafeRawPointer(pixels), length: 64, width: 6, height: 8, stride: 8)

do {
  let queue = DispatchQueue(label: "frames")
  let decoder = FakeDecoder()
  var firstFrames: [String] = []
  let frames = ScanFrames(decoder: decoder, queue: queue) { firstFrames.append("\($0)x\($1)") }
  let reading = DispatchSemaphore(value: 0)
  let carryOn = DispatchSemaphore(value: 0)
  var offered = false
  decoder.whileOffering = {
    offered = true
    reading.signal()
    carryOn.wait()
  }
  var shown = false
  queue.async {
    shown = frames.frame(width: 6, height: 8, luma: luma)
    // A frame that was never offered must not leave the check waiting.
    if !offered {
      reading.signal()
    }
  }
  reading.wait()
  frames.close { decoder.log.append("closed") }
  check("the decoder is not released while it reads a frame", decoder.log, equals: [])
  carryOn.signal()
  queue.sync {}
  check(
    "the decoder is released once the frame it read returned",
    decoder.log,
    equals: ["offer 6x8/8", "release", "closed"]
  )
  check("a frame read before closing is shown", shown, equals: true)
  check("the first frame is told with its size", firstFrames, equals: ["6x8"])

  decoder.whileOffering = {}
  let late = queue.sync { frames.frame(width: 6, height: 8, luma: luma) }
  check("a frame after closing is neither read nor shown", late, equals: false)
  check("nor does it reach the released decoder", decoder.log.count, equals: 3)
}

do {
  let queue = DispatchQueue(label: "frames")
  let decoder = FakeDecoder()
  var firstFrames = 0
  let frames = ScanFrames(decoder: decoder, queue: queue) { _, _ in firstFrames += 1 }
  queue.sync {
    check(
      "a frame without luma is shown all the same",
      frames.frame(width: 6, height: 8, luma: nil),
      equals: true
    )
    _ = frames.frame(width: 6, height: 8, luma: luma)
  }
  check("only the frame with luma is read", decoder.log, equals: ["offer 6x8/8"])
  check("the first frame is told once", firstFrames, equals: 1)
}
pixels.deallocate()

// MARK: Frames as the sensor lies

/// A connection as AVFoundation hands it over: turned and, as for a camera
/// facing the user, mirrored automatically. Setting the mirroring while it
/// is adjusted automatically raises an exception there, which this records.
final class FakeConnection: VideoConnection {
  var automaticallyAdjustsVideoMirroring = true
  var isVideoMirroringSupported = true
  var rotationSupported = true
  var videoRotationAngle: CGFloat = 90
  var raised = false
  var mirroringWrites = 0
  var mirrored = true

  var isVideoMirrored: Bool {
    get { mirrored }
    set {
      mirroringWrites += 1
      if automaticallyAdjustsVideoMirroring || !isVideoMirroringSupported {
        raised = true
      }
      mirrored = newValue
    }
  }

  func isVideoRotationAngleSupported(_ videoRotationAngle: CGFloat) -> Bool {
    rotationSupported
  }
}

do {
  let connection = FakeConnection()
  SensorConnection.keepAsSensorLies(connection)
  check("frames are not turned on the way", connection.videoRotationAngle, equals: 0)
  check("nor mirrored", connection.isVideoMirrored, equals: false)
  check(
    "mirroring is no longer adjusted for the camera",
    connection.automaticallyAdjustsVideoMirroring,
    equals: false
  )
  check("the mirroring is set only once it may be", connection.raised, equals: false)
}
do {
  let connection = FakeConnection()
  connection.rotationSupported = false
  connection.isVideoMirroringSupported = false
  SensorConnection.keepAsSensorLies(connection)
  check("an angle the connection cannot take is not set", connection.videoRotationAngle, equals: 90)
  check("mirroring it cannot do is not set", connection.mirroringWrites, equals: 0)
}

// MARK: Fitting the camera in

/// A session as AVFoundation keeps one: with no camera it takes any preset,
/// and it refuses a camera that lacks the size of the preset it has.
final class FakeCaptureSession: CaptureSessionInputs {
  let sizes: [String: AVCaptureSession.Preset]
  var inputs: [String] = []
  var sessionPreset: AVCaptureSession.Preset = .high

  init(_ sizes: [String: AVCaptureSession.Preset]) {
    self.sizes = sizes
  }

  private func has(_ camera: String, _ preset: AVCaptureSession.Preset) -> Bool {
    preset == .high || sizes[camera] == preset
  }

  func canAddInput(_ input: String) -> Bool {
    has(input, sessionPreset)
  }

  func addInput(_ input: String) {
    inputs.append(input)
  }

  func canSetSessionPreset(_ preset: AVCaptureSession.Preset) -> Bool {
    inputs.allSatisfy { has($0, preset) }
  }
}

do {
  let session = FakeCaptureSession(["webcam": .hd1280x720])
  check("a camera with 1280x720 goes in", CameraInput.add("webcam", to: session), equals: true)
  check("and gives frames of that size", session.sessionPreset, equals: .hd1280x720)
}
do {
  let session = FakeCaptureSession([:])
  check(
    "a camera without 1280x720, such as one upright, goes in",
    CameraInput.add("upright", to: session),
    equals: true
  )
  check("and gives frames of its own size", session.sessionPreset, equals: .high)
  check("once", session.inputs, equals: ["upright"])
}

// MARK: Asking for access

final class FakeHost: CameraAccessHost {
  var hasCamera = true
  var statusReads = 0
  var requests: [(Bool) -> Void] = []
  private var answer = AVAuthorizationStatus.notDetermined

  var status: AVAuthorizationStatus {
    get {
      statusReads += 1
      return answer
    }
    set { answer = newValue }
  }

  func request(_ answered: @escaping (Bool) -> Void) {
    requests.append(answered)
  }
}

func outcomes(_ host: FakeHost, asking times: Int = 1) -> (CameraAccess, [CameraAccess.Outcome]) {
  let access = CameraAccess(host: host)
  var got: [CameraAccess.Outcome] = []
  for _ in 0..<times {
    access.ask { got.append($0) }
  }
  return (access, got)
}

do {
  let host = FakeHost()
  host.hasCamera = false
  let (_, got) = outcomes(host)
  check("no camera is told without asking", got, equals: [.refused(.noCamera, askInSettings: false)])
  check("and the user is not asked", host.requests.count, equals: 0)
}
for status in [AVAuthorizationStatus.notDetermined, .authorized, .denied, .restricted] {
  for present in [true, false] {
    let host = FakeHost()
    host.hasCamera = present
    host.status = status
    host.statusReads = 0
    check(
      "a camera is there or not whatever access was given (\(status.rawValue), \(present))",
      CameraAccess(host: host).isPresent,
      equals: present
    )
    check("telling it does not look at access", host.statusReads, equals: 0)
    check("nor asks the user", host.requests.count, equals: 0)
  }
}
do {
  let host = FakeHost()
  host.status = .authorized
  check("access given before is used", outcomes(host).1, equals: [.granted])
}
do {
  let host = FakeHost()
  host.status = .denied
  check(
    "a refusal sends the user to the settings",
    outcomes(host).1,
    equals: [.refused(.permissionDenied, askInSettings: true)]
  )
}
do {
  let host = FakeHost()
  host.status = .restricted
  check(
    "a camera the device's owner disallowed cannot be had",
    outcomes(host).1,
    equals: [.refused(.unavailable, askInSettings: false)]
  )
}
do {
  let host = FakeHost()
  let access = CameraAccess(host: host)
  var got: [CameraAccess.Outcome] = []
  access.ask { got.append($0) }
  access.ask { got.append($0) }
  check("the user is asked once however often access is asked for", host.requests.count, equals: 1)
  check("nobody hears before the user answered", got, equals: [])
  host.requests[0](true)
  check("everyone hears the answer", got, equals: [.granted, .granted])
  access.ask { got.append($0) }
  check("a later question asks the user anew", host.requests.count, equals: 2)
  host.requests[1](false)
  check(
    "saying no sends the user to the settings",
    got.last,
    equals: .refused(.permissionDenied, askInSettings: true)
  )
}

// MARK: Telling what went wrong

check(
  "a camera another app holds is busy",
  QrCameraProblem.of(AVError(.deviceInUseByAnotherApplication)),
  equals: .busy
)
check(
  "a camera another session holds is busy",
  QrCameraProblem.of(AVError(.deviceAlreadyUsedByAnotherSession)),
  equals: .busy
)
check(
  "a camera gone is no camera",
  QrCameraProblem.of(AVError(.deviceNotConnected)),
  equals: .noCamera
)
check(
  "access taken away is a refusal",
  QrCameraProblem.of(AVError(.applicationIsNotAuthorizedToUseDevice)),
  equals: .permissionDenied
)
check(
  "anything else failed",
  QrCameraProblem.of(AVError(.unknown)),
  equals: .failed
)
check(
  "an error not of AVFoundation failed",
  QrCameraProblem.of(CocoaError(.fileNoSuchFile)),
  equals: .failed
)

#if os(iOS)
check(
  "the background stops the camera without a word",
  QrCameraProblem.of(interruption: .videoDeviceNotAvailableInBackground),
  equals: nil
)
check(
  "a phone call takes only the microphone",
  QrCameraProblem.of(interruption: .audioDeviceInUseByAnotherClient),
  equals: nil
)
check(
  "another app taking the camera makes it busy",
  QrCameraProblem.of(interruption: .videoDeviceInUseByAnotherClient),
  equals: .busy
)
check(
  "apps side by side make it busy",
  QrCameraProblem.of(interruption: .videoDeviceNotAvailableWithMultipleForegroundApps),
  equals: .busy
)
check(
  "a hot device fails",
  QrCameraProblem.of(interruption: .videoDeviceNotAvailableDueToSystemPressure),
  equals: .failed
)
check("no reason fails", QrCameraProblem.of(interruption: nil), equals: .failed)
#elseif os(macOS)
check("a Mac's interruption is another app", QrCameraProblem.ofInterruption, equals: .busy)
#endif

if failures > 0 {
  print("\(failures) check(s) failed")
  exit(1)
}
print("all checks passed")
