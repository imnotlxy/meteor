import Foundation

/// One capture, as [ShareDesk] runs it.
protocol ShareCapture: AnyObject {
  func start(completion: @escaping (CaptureStart) -> Void)

  /// [completion] is told whether nothing is captured any more.
  func stop(completion: @escaping (Bool) -> Void)

  /// Takes what is captured back from whoever it was handed to, as nobody
  /// is left to ask for that.
  func release()
}

/// What Dart is told of a share.
enum ShareEvent: Equatable {
  case picked(Int, SharePick)
  case ended(Int, ShareEnd)
}

enum CaptureAnswer<Capture> {
  case started(Capture)
  case refused(ShareEnd)
}

/// The system's picker, as far as shares need it.
struct SharePicker {
  /// Starts and stops listening to what the user does at the picker.
  var watch: () -> Void
  var unwatch: () -> Void

  /// An active picker keeps the app among those the system offers to share
  /// to, so it is the app's only while it asks or shares.
  var setActive: (Bool) -> Void
  var present: () -> Void
}

/// The shares of one run of the app's Dart side, from asking the user to
/// the end of each capture. Everything runs on the main thread.
final class ShareDesk<Filter, Capture: ShareCapture> {
  /// Makes the capture of what the user picked, or `nil` when there is
  /// nothing to hand the frames to. The closure is called when the system
  /// ends the capture, with whether it captures nothing any more.
  typealias MakeCapture = (Filter, @escaping (ShareEnd, Bool) -> Void) -> Capture?

  private let picker: SharePicker
  private let makeCapture: MakeCapture
  private let tell: (ShareEvent) -> Void
  private var ledger = ShareLedger<Filter, Capture>()
  private var watching = false

  /// Captures the system failed to stop, to be stopped whenever anything
  /// else is.
  private var unstopped: [Capture] = []

  init(
    picker: SharePicker,
    makeCapture: @escaping MakeCapture,
    tell: @escaping (ShareEvent) -> Void
  ) {
    self.picker = picker
    self.makeCapture = makeCapture
    self.tell = tell
  }

  var captures: [Capture] { ledger.captures }

  func open(_ share: Int) {
    if let superseded = ledger.ask(share) {
      tell(.picked(superseded, .cancelled))
    }
    if !watching {
      watching = true
      picker.watch()
    }
    picker.setActive(true)
    picker.present()
  }

  func capture(_ share: Int, completion: @escaping (CaptureAnswer<Capture>) -> Void) {
    guard let filter = ledger.picked(share), ledger.capturing(share) == nil else {
      completion(.refused(.ended))
      return
    }
    let made = makeCapture(filter) { [weak self] end, stopped in
      self?.ended(share, end, stopped: stopped)
    }
    guard let made else {
      completion(.refused(.failed))
      return
    }
    ledger.capture(share, with: made)
    made.start { outcome in
      // A capture that did not start leaves the share with nothing to
      // capture, for Dart to close.
      switch outcome {
      case .started: completion(.started(made))
      case .ended: completion(.refused(.ended))
      case .failed(let error): completion(.refused(ShareEnd.refusal(error)))
      }
    }
  }

  func close(_ share: Int) {
    stop(ledger.close(share).map { [$0] } ?? [])
    settle()
  }

  /// Ends every share, as those of a Dart side that is gone: nobody is
  /// left to close them or to stop their tracks.
  func forget() {
    let captures = ledger.forget()
    stop(captures)
    captures.forEach { $0.release() }
    settle()
  }

  /// Like [forget], and the picker is let go of.
  func shutDown() {
    forget()
    if watching {
      watching = false
      picker.unwatch()
    }
  }

  // MARK: What the user did at the picker

  func picked(_ filter: Filter) {
    guard let share = ledger.pick(filter) else { return }
    tell(.picked(share, .ready))
  }

  func cancelled() {
    guard let share = ledger.giveUp() else { return }
    settle()
    tell(.picked(share, .cancelled))
  }

  func pickerFailed(_ error: Error) {
    guard let share = ledger.giveUp() else { return }
    settle()
    tell(.picked(share, ShareEnd.refusal(error) == .denied ? .denied : .failed))
  }

  private func ended(_ share: Int, _ end: ShareEnd, stopped: Bool) {
    guard let capture = ledger.close(share) else { return }
    if !stopped { unstopped.append(capture) }
    settle()
    tell(.ended(share, end))
  }

  private func stop(_ captures: [Capture]) {
    let all = unstopped + captures
    unstopped = []
    for capture in all {
      capture.stop { [weak self] stopped in
        if !stopped { self?.unstopped.append(capture) }
      }
    }
  }

  private func settle() {
    if ledger.idle { picker.setActive(false) }
  }
}
