// Checks for the plugin's Flutter-free logic, which `flutter test` cannot run.
// On a Mac, from packages/meteor_screen_share/macos:
//   S=meteor_screen_share/Sources/meteor_screen_share
//   swiftc $S/CaptureGeometry.swift $S/FrameContent.swift $S/ShareEnd.swift \
//     $S/CaptureLifecycle.swift $S/ShareLedger.swift $S/ShareDesk.swift \
//     checks/main.swift -o /tmp/meteor-screen-share-checks && /tmp/meteor-screen-share-checks
import Foundation
import ScreenCaptureKit

var failures = 0

func check<T: Equatable>(_ name: String, _ got: T, equals expected: T) {
  if got != expected {
    failures += 1
    print("FAIL \(name): got \(got), expected \(expected)")
  }
}

func size(_ width: Int, _ height: Int) -> PixelSize { PixelSize(width: width, height: height) }

check(
  "a screen is captured at its pixels",
  CaptureGeometry.frameSize(content: CGSize(width: 1280, height: 720), scale: 2),
  equals: size(2560, 1440)
)
check(
  "a larger screen is scaled down keeping its shape",
  CaptureGeometry.frameSize(content: CGSize(width: 2560, height: 1440), scale: 2),
  equals: size(2560, 1440)
)
check(
  "a tall window is limited by its height",
  CaptureGeometry.frameSize(content: CGSize(width: 800, height: 1600), scale: 2),
  equals: size(720, 1440)
)
check(
  "odd sizes are made even",
  CaptureGeometry.frameSize(content: CGSize(width: 501, height: 301.5), scale: 1),
  equals: size(500, 300)
)
check(
  "nothing is smaller than an encoder takes",
  CaptureGeometry.frameSize(content: .zero, scale: 2),
  equals: size(2, 2)
)
check(
  "a screen larger than the limit by no round factor still fills it",
  CaptureGeometry.frameSize(content: CGSize(width: 3008, height: 1692), scale: 2),
  equals: size(2560, 1440)
)

func rect(_ x: Int, _ y: Int, _ width: Int, _ height: Int) -> PixelRect {
  PixelRect(x: x, y: y, width: width, height: height)
}

func crop(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) -> PixelRect? {
  CaptureGeometry.crop(content: CGRect(x: x, y: y, width: width, height: height), in: size(640, 480))
}

check("content that fills the frame is not cropped", crop(0, 0, 640, 480), equals: nil)
check(
  "a window that shrank is cropped to what is left of it",
  crop(0, 0, 501, 300),
  equals: rect(0, 0, 500, 300)
)
check(
  "a window that grew is not cropped beyond the frame",
  crop(0, 0, 900, 300),
  equals: rect(0, 0, 640, 300)
)
check(
  "content away from the corner is cropped where it is",
  crop(20, 40, 300, 200),
  equals: rect(20, 40, 300, 200)
)
check(
  "the corner of a crop is on even pixels, as the colour planes need",
  crop(11, 41.5, 300, 200),
  equals: rect(10, 40, 300, 200)
)
check(
  "content reaching out of the frame is cropped to the frame",
  crop(600, 400, 300, 200),
  equals: rect(600, 400, 40, 80)
)
check("content outside the frame is not cropped to nothing", crop(640, 0, 300, 200), equals: nil)
check("nor content beyond it", crop(700, 500, 300, 200), equals: nil)
check("too little content is not cropped to", crop(0, 0, 1, 200), equals: nil)

func attachments(
  _ content: CGRect,
  pointScale: CGFloat,
  contentScale: CGFloat,
  status: SCFrameStatus = .complete
) -> [SCStreamFrameInfo: Any] {
  [
    .status: status.rawValue,
    .contentRect: content.dictionaryRepresentation,
    .scaleFactor: pointScale,
    .contentScale: contentScale,
  ]
}

func plan(
  _ content: CGRect,
  pointScale: CGFloat,
  contentScale: CGFloat,
  buffer: PixelSize,
  asked: PixelSize
) -> FramePlan {
  FramePlan(
    content: FrameContent(
      attachments(content, pointScale: pointScale, contentScale: contentScale)
    ),
    buffer: buffer,
    asked: asked
  )
}

func framePlan(ask: PixelSize?, crop: PixelRect?) -> FramePlan {
  var plan = FramePlan(content: nil, buffer: size(2, 2), asked: size(2, 2))
  plan.ask = ask
  plan.crop = crop
  return plan
}

let window = CGRect(x: 0, y: 0, width: 400, height: 300)
check(
  "attachments are read as they come",
  FrameContent(attachments(window, pointScale: 2, contentScale: 0.5)),
  equals: FrameContent(rect: window, pointScale: 2, contentScale: 0.5)
)
check(
  "attachments that miss a part tell nothing",
  FrameContent([.contentRect: window.dictionaryRepresentation, .scaleFactor: CGFloat(2)]),
  equals: nil
)
check(
  "a frame with a new picture is complete",
  FrameContent.isComplete(attachments(window, pointScale: 2, contentScale: 1)),
  equals: true
)
for status in [SCFrameStatus.idle, .blank, .suspended, .started, .stopped] {
  check(
    "a frame that is \(status.rawValue) is not",
    FrameContent.isComplete(attachments(window, pointScale: 2, contentScale: 1, status: status)),
    equals: false
  )
}
check("a frame without a status is not complete", FrameContent.isComplete([:]), equals: false)
check(
  "a frame without attachments is sent whole",
  FramePlan(content: nil, buffer: size(800, 600), asked: size(800, 600)),
  equals: framePlan(ask: nil, crop: nil)
)
check(
  "a window on a dense screen fills the frame asked for",
  plan(window, pointScale: 2, contentScale: 1, buffer: size(800, 600), asked: size(800, 600)),
  equals: framePlan(ask: nil, crop: nil)
)
check(
  "a window that shrank is cropped and asked for at its size",
  plan(
    CGRect(x: 0, y: 0, width: 300, height: 200),
    pointScale: 2, contentScale: 1, buffer: size(800, 600), asked: size(800, 600)
  ),
  equals: framePlan(ask: size(600, 400), crop: rect(0, 0, 600, 400))
)
check(
  "and is sent whole once the frames come at that size",
  plan(
    CGRect(x: 0, y: 0, width: 300, height: 200),
    pointScale: 2, contentScale: 1, buffer: size(600, 400), asked: size(600, 400)
  ),
  equals: framePlan(ask: nil, crop: nil)
)
check(
  "a window that then grew, scaled down to fit, is asked for at its size",
  plan(
    CGRect(x: 0, y: 0, width: 250, height: 200),
    pointScale: 2, contentScale: 0.5, buffer: size(600, 400), asked: size(600, 400)
  ),
  equals: framePlan(ask: size(1000, 800), crop: rect(0, 0, 500, 400))
)
check(
  "a size asked for is not asked for again while old frames come",
  plan(
    CGRect(x: 0, y: 0, width: 250, height: 200),
    pointScale: 2, contentScale: 0.5, buffer: size(600, 400), asked: size(1000, 800)
  ),
  equals: framePlan(ask: nil, crop: rect(0, 0, 500, 400))
)
check(
  "a screen larger than the limit is sent whole at the limit",
  plan(
    CGRect(x: 0, y: 0, width: 1280, height: 720),
    pointScale: 2, contentScale: 2560.0 / 6016.0, buffer: size(2560, 1440),
    asked: size(2560, 1440)
  ),
  equals: framePlan(ask: nil, crop: nil)
)
check(
  "content away from the corner of the frame is cropped in pixels",
  plan(
    CGRect(x: 10, y: 20, width: 300, height: 200),
    pointScale: 2, contentScale: 1, buffer: size(800, 600), asked: size(600, 400)
  ),
  equals: framePlan(ask: nil, crop: rect(20, 40, 600, 400))
)

func streamError(_ code: SCStreamError.Code) -> NSError {
  NSError(domain: SCStreamErrorDomain, code: code.rawValue)
}

check("a declined recording is a denial", ShareEnd(streamError(.userDeclined)), equals: .denied)
for code in [SCStreamError.Code.userStopped, .systemStoppedStream, .noCaptureSource] {
  check("a stream ended as \(code.rawValue) just ended", ShareEnd(streamError(code)), equals: .ended)
}
check("another capture error is a failure", ShareEnd(streamError(.internalError)), equals: .failed)
check(
  "the same code of another domain is a failure",
  ShareEnd(NSError(domain: NSCocoaErrorDomain, code: SCStreamError.Code.userDeclined.rawValue)),
  equals: .failed
)
check(
  "a code the system has no name for is a failure",
  ShareEnd(NSError(domain: SCStreamErrorDomain, code: 1)),
  equals: .failed
)
check(
  "a capture not started for a denial is denied",
  ShareEnd.refusal(streamError(.userDeclined)),
  equals: .denied
)
check(
  "one not started for anything else has failed",
  ShareEnd.refusal(streamError(.userStopped)),
  equals: .failed
)
check(
  "a stream the system will not stop as it does not run is stopped",
  ShareEnd.provesStopped(streamError(.attemptToStopStreamState)),
  equals: true
)
check(
  "one it failed to stop otherwise is not",
  ShareEnd.provesStopped(streamError(.internalError)),
  equals: false
)
check(
  "nor for the same code of another domain",
  ShareEnd.provesStopped(
    NSError(domain: NSCocoaErrorDomain, code: SCStreamError.Code.attemptToStopStreamState.rawValue)
  ),
  equals: false
)

/// A stream that answers when the check says so.
final class FakeStream {
  var starts: [(Error?) -> Void] = []
  var stops: [(Error?) -> Void] = []
  var ends: [String] = []
  var started: [String] = []
  var stopped: [Bool] = []

  lazy var lifecycle = CaptureLifecycle(
    start: { self.starts.append($0) },
    stop: { self.stops.append($0) },
    provesStopped: ShareEnd.provesStopped,
    onEnded: { end, stopped in self.ends.append("\(end.rawValue) \(stopped)") }
  )

  func start() {
    lifecycle.start { outcome in
      switch outcome {
      case .started: self.started.append("started")
      case .ended: self.started.append("ended")
      case .failed: self.started.append("failed")
      }
    }
  }

  func stop() {
    lifecycle.stop { self.stopped.append($0) }
  }

  /// A stream that runs.
  static func running() -> FakeStream {
    let stream = FakeStream()
    stream.start()
    stream.starts[0](nil)
    return stream
  }
}

var stream = FakeStream.running()
check("a stream that started runs", stream.lifecycle.state, equals: .running)
check("and its start says so", stream.started, equals: ["started"])
stream.stop()
check("a stream being stopped is not stopped yet", stream.stopped, equals: [])
check("but stopping", stream.lifecycle.state, equals: .stopping)
stream.stop()
check("stopping twice asks the system once", stream.stops.count, equals: 1)
stream.stops[0](nil)
check("and tells both once it stopped", stream.stopped, equals: [true, true])
check("a stopped stream is stopped", stream.lifecycle.state, equals: .stopped)
stream.stop()
check("stopping a stopped stream asks nothing", stream.stops.count, equals: 1)
check("and is told at once", stream.stopped, equals: [true, true, true])
stream.lifecycle.systemStopped(streamError(.userStopped))
stream.lifecycle.sourceWentAway()
check("whoever stopped a stream is not told that it ended", stream.ends, equals: [])

stream = FakeStream()
stream.start()
stream.stop()
check("a stream that starts is not asked to stop", stream.stops.count, equals: 0)
check("and its stop waits", stream.stopped, equals: [])
stream.starts[0](nil)
check("it is asked to once it started", stream.stops.count, equals: 1)
check("its start is told it ended", stream.started, equals: ["ended"])
stream.stops[0](streamError(.internalError))
check("a stop that failed says so", stream.stopped, equals: [false])
check("and leaves the stream running", stream.lifecycle.state, equals: .running)
stream.stop()
check("so that it can be stopped again", stream.stops.count, equals: 2)
stream.stops[1](nil)
check("which says it stopped", stream.stopped, equals: [false, true])
check("and nobody is told that it ended", stream.ends, equals: [])

stream = FakeStream()
stream.start()
stream.stop()
stream.starts[0](streamError(.userDeclined))
check("a stream that failed to start is stopped", stream.stopped, equals: [true])
check("without asking the system", stream.stops.count, equals: 0)
check("and its start is told why", stream.started, equals: ["failed"])
check("and that is all its owner hears", stream.ends, equals: [])

stream = FakeStream()
stream.stop()
stream.start()
check("a stream stopped before it started never starts", stream.starts.count, equals: 0)
check("and says so", stream.started, equals: ["ended"])

stream = FakeStream.running()
stream.stop()
stream.stops[0](streamError(.attemptToStopStreamState))
check("a stream that was not running any more is stopped", stream.stopped, equals: [true])

for (code, end) in [
  (SCStreamError.Code.userStopped, "ended"), (.userDeclined, "denied"), (.internalError, "failed"),
] {
  stream = FakeStream.running()
  stream.lifecycle.systemStopped(streamError(code))
  check("a stream the system stopped as \(code.rawValue) has \(end)", stream.ends, equals: ["\(end) true"])
  stream.lifecycle.systemStopped(streamError(code))
  stream.lifecycle.sourceWentAway()
  check("which is told once", stream.ends.count, equals: 1)
  stream.stop()
  check("and leaves nothing to ask the system", stream.stops.count, equals: 0)
  check("when it is stopped", stream.stopped, equals: [true])
}

stream = FakeStream.running()
stream.lifecycle.sourceWentAway()
check("a stream whose source went away is stopped", stream.stops.count, equals: 1)
check("and has not ended before it is", stream.ends, equals: [])
stream.stops[0](nil)
check("then it just ended", stream.ends, equals: ["ended true"])
stream.lifecycle.systemStopped(streamError(.internalError))
check("whatever the system says afterwards", stream.ends, equals: ["ended true"])

stream = FakeStream.running()
stream.lifecycle.sourceWentAway()
stream.lifecycle.systemStopped(streamError(.internalError))
check("a source gone before the system stops the stream just ended", stream.ends, equals: ["ended true"])
stream.stops[0](nil)
check("also when the stop answers late", stream.ends, equals: ["ended true"])

stream = FakeStream.running()
stream.lifecycle.systemStopped(streamError(.internalError))
stream.lifecycle.sourceWentAway()
check("a stream stopped before its source went away ended as it stopped", stream.ends, equals: ["failed true"])
check("and is not stopped again", stream.stops.count, equals: 0)

stream = FakeStream.running()
stream.lifecycle.sourceWentAway()
stream.stops[0](streamError(.internalError))
check("a source gone ends the share though the stream would not stop", stream.ends, equals: ["ended false"])
check("which still runs", stream.lifecycle.state, equals: .running)

stream = FakeStream.running()
stream.lifecycle.sourceWentAway()
stream.stop()
check("stopping a stream whose source went away asks the system once", stream.stops.count, equals: 1)
stream.stops[0](nil)
check("and both hear of it", [stream.ends, ["\(stream.stopped)"]], equals: [["ended true"], ["[true]"]])

stream = FakeStream.running()
stream.stop()
stream.lifecycle.systemStopped(streamError(.userStopped))
check("a stream the system stopped while it was being stopped is stopped", stream.stopped, equals: [true])
check("and did not end for its owner", stream.ends, equals: [])
stream.stops[0](streamError(.internalError))
check("whatever its stop answers afterwards", stream.lifecycle.state, equals: .stopped)
stream.stop()
check("so that nothing is left to ask the system", stream.stops.count, equals: 1)

stream = FakeStream()
stream.start()
stream.lifecycle.systemStopped(streamError(.userStopped))
check("a stream the system stopped while it started has ended", stream.ends, equals: ["ended true"])
stream.starts[0](nil)
check("and has not started", stream.started, equals: ["ended"])
check("but is stopped", stream.lifecycle.state, equals: .stopped)

stream = FakeStream()
stream.start()
stream.stop()
stream.lifecycle.sourceWentAway()
stream.starts[0](nil)
stream.stops[0](streamError(.internalError))
stream.lifecycle.sourceWentAway()
check("a source gone from a stream its owner stops asks the system nothing more", stream.stops.count, equals: 1)
stream.stop()
stream.stops[1](nil)
check("and ends nothing for the owner", stream.ends, equals: [])

stream = FakeStream()
stream.start()
stream.lifecycle.sourceWentAway()
stream.starts[0](nil)
check("a source gone while the stream starts stops it once started", stream.stops.count, equals: 1)

final class FakeCapture: ShareCapture {
  var onEnded: (ShareEnd, Bool) -> Void = { _, _ in }
  var starts: [(CaptureStart) -> Void] = []
  var stops: [(Bool) -> Void] = []
  var released = 0

  func start(completion: @escaping (CaptureStart) -> Void) { starts.append(completion) }
  func stop(completion: @escaping (Bool) -> Void) { stops.append(completion) }
  func release() { released += 1 }
}

final class Shares {
  var picker: [String] = []
  var told: [ShareEvent] = []
  var made: [FakeCapture] = []
  var answers: [String] = []
  var refuseToMake = false

  lazy var desk = ShareDesk<String, FakeCapture>(
    picker: SharePicker(
      watch: { self.picker.append("watch") },
      unwatch: { self.picker.append("unwatch") },
      setActive: { self.picker.append($0 ? "active" : "inactive") },
      present: { self.picker.append("present") }
    ),
    makeCapture: { _, onEnded in
      guard !self.refuseToMake else { return nil }
      let capture = FakeCapture()
      capture.onEnded = onEnded
      self.made.append(capture)
      return capture
    },
    tell: { self.told.append($0) }
  )

  func capture(_ share: Int) {
    desk.capture(share) { answer in
      switch answer {
      case .started: self.answers.append("started")
      case .refused(let why): self.answers.append(why.rawValue)
      }
    }
  }

  /// A desk whose share 1 is captured.
  static func sharing() -> Shares {
    let shares = Shares()
    shares.desk.open(1)
    shares.desk.picked("screen")
    shares.capture(1)
    shares.made[0].starts[0](.started)
    shares.picker = []
    shares.told = []
    return shares
  }
}

var shares = Shares()
shares.desk.open(1)
check("opening a share shows the picker", shares.picker, equals: ["watch", "active", "present"])
shares.desk.open(2)
check("a second share takes the picker over", shares.told, equals: [.picked(1, .cancelled)])
check(
  "which is watched once",
  shares.picker,
  equals: ["watch", "active", "present", "active", "present"]
)
shares.capture(2)
check("a share nothing was picked for is not captured", shares.answers, equals: ["ended"])
shares.desk.picked("screen")
check("a pick is told for the share asked for", shares.told.last, equals: .picked(2, .ready))
shares.capture(2)
check("a picked share is captured", shares.made.count, equals: 1)
shares.capture(2)
check("but once", [shares.made.count, shares.made[0].starts.count], equals: [1, 1])
shares.made[0].starts[0](.started)
check("and says when it started", shares.answers, equals: ["ended", "ended", "started"])

shares = Shares()
shares.desk.open(1)
shares.desk.cancelled()
check("a picker cancelled is told", shares.told, equals: [.picked(1, .cancelled)])
check("and let go of", shares.picker.last, equals: "inactive")
shares = Shares.sharing()
shares.desk.open(2)
shares.desk.cancelled()
check("a picker cancelled while a share is on stays the app's", shares.picker, equals: ["active", "present"])
shares.desk.open(2)
shares.desk.pickerFailed(streamError(.userDeclined))
check("a picker the system denies is told as denied", shares.told.last, equals: .picked(2, .denied))
shares.desk.open(3)
shares.desk.pickerFailed(streamError(.internalError))
check("one that fails as failed", shares.told.last, equals: .picked(3, .failed))

for (outcome, answer) in [
  (CaptureStart.failed(streamError(.userDeclined)), "denied"),
  (.failed(streamError(.internalError)), "failed"),
  (.ended, "ended"),
] {
  shares = Shares()
  shares.desk.open(1)
  shares.desk.picked("screen")
  shares.capture(1)
  shares.made[0].starts[0](outcome)
  check("a capture that did not start is refused as \(answer)", shares.answers, equals: [answer])
}
shares = Shares()
shares.refuseToMake = true
shares.desk.open(1)
shares.desk.picked("screen")
shares.capture(1)
check("a capture there is nothing to make of has failed", shares.answers, equals: ["failed"])

for end in [ShareEnd.ended, .denied, .failed] {
  shares = Shares.sharing()
  shares.made[0].onEnded(end, true)
  check("a share the system ended as \(end.rawValue) is told so", shares.told, equals: [.ended(1, end)])
  check("and the picker let go of", shares.picker, equals: ["inactive"])
  shares.made[0].onEnded(end, true)
  check("once", shares.told.count, equals: 1)
  shares.desk.close(1)
  check("and has nothing to stop when Dart closes it", shares.made[0].stops.count, equals: 0)
}

shares = Shares.sharing()
shares.desk.close(1)
check("closing a share stops its capture", shares.made[0].stops.count, equals: 1)
check("which Dart takes back itself", shares.made[0].released, equals: 0)
check("and lets go of the picker", shares.picker, equals: ["inactive"])
shares.made[0].onEnded(.failed, true)
check("a closed share does not end again", shares.told, equals: [])

shares = Shares.sharing()
shares.desk.forget()
check("forgetting stops what is captured without a share being opened", shares.made[0].stops.count, equals: 1)
check("and takes it back", shares.made[0].released, equals: 1)
check("and lets go of the picker, which stays watched", shares.picker, equals: ["inactive"])
check("with nobody to tell", shares.told, equals: [])
shares.desk.open(2)
check("the picker is not watched twice afterwards", shares.picker, equals: ["inactive", "active", "present"])

shares = Shares.sharing()
shares.desk.open(2)
shares.picker = []
shares.desk.shutDown()
check("shutting down stops what is captured", shares.made[0].stops.count, equals: 1)
check("takes it back", shares.made[0].released, equals: 1)
check("and lets go of the picker for good", shares.picker, equals: ["inactive", "unwatch"])
shares.desk.shutDown()
check("once", shares.picker, equals: ["inactive", "unwatch", "inactive"])
shares.desk.picked("screen")
check("what was asked for then is asked for no more", shares.told, equals: [])

shares = Shares()
shares.desk.shutDown()
check("a picker never watched is not let go of", shares.picker, equals: ["inactive"])

shares = Shares.sharing()
shares.desk.close(1)
shares.made[0].stops[0](false)
shares.desk.open(2)
shares.desk.close(2)
check("a capture that would not stop is stopped again with the next share closed", shares.made[0].stops.count, equals: 2)
shares.made[0].stops[1](false)
shares.desk.forget()
check("and when everything is forgotten", shares.made[0].stops.count, equals: 3)
shares.made[0].stops[2](true)
shares.desk.shutDown()
check("until it stopped", shares.made[0].stops.count, equals: 3)

shares = Shares.sharing()
shares.made[0].onEnded(.ended, false)
check("a share that ended without its capture stopping is told", shares.told, equals: [.ended(1, .ended)])
shares.desk.shutDown()
check("and its capture stopped later", shares.made[0].stops.count, equals: 1)

var ledger = ShareLedger<String, Int>()
check("a new ledger is idle", ledger.idle, equals: true)
check("the first share supersedes none", ledger.ask(1), equals: nil)
check("asking again for the same share supersedes none", ledger.ask(1), equals: nil)
check("a second share supersedes the first", ledger.ask(2), equals: 1)
check("a ledger asking is not idle", ledger.idle, equals: false)
check("the pick is for the share asked for", ledger.pick("screen"), equals: 2)
check("the picked share has its filter", ledger.picked(2), equals: "screen")
check("the superseded share has none", ledger.picked(1), equals: nil)
check("a pick nobody asked for is for no share", ledger.pick("window"), equals: nil)
check("a picker closed when nothing is asked gives up none", ledger.giveUp(), equals: nil)
ledger.capture(2, with: 20)
check("a picked share is captured", ledger.capturing(2), equals: 20)
ledger.capture(3, with: 30)
check("a share never picked is not", ledger.capturing(3), equals: nil)
check("a third share asked meanwhile supersedes none", ledger.ask(3), equals: nil)
check("giving up names the share asked for", ledger.giveUp(), equals: 3)
check("a ledger sharing is not idle", ledger.idle, equals: false)
check("closing returns the capture to stop", ledger.close(2), equals: 20)
check("closing twice returns none", ledger.close(2), equals: nil)
check("a ledger with every share closed is idle", ledger.idle, equals: true)

_ = ledger.ask(4)
_ = ledger.pick("screen")
ledger.capture(4, with: 40)
_ = ledger.ask(5)
check("closing the share asked for stops asking", ledger.close(5), equals: nil)
check("and leaves no share to give up", ledger.giveUp(), equals: nil)
check("forgetting returns the captures to stop", ledger.forget(), equals: [40])
check("a ledger that forgot is idle", ledger.idle, equals: true)

if failures > 0 {
  print("\(failures) failed")
  exit(1)
}
print("ok")
