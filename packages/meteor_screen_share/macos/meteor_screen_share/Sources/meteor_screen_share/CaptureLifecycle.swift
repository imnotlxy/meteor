import Foundation

/// How starting a capture came out.
enum CaptureStart {
  case started

  /// It was stopped, or the system ended it, before it had started.
  case ended
  case failed(Error)
}

/// What one capture is at, and when the system is asked to start and stop
/// it. All of it runs on one thread.
///
/// The system is asked to stop only a stream that runs: a stop wanted while
/// it starts is done once it has started. A stream is stopped once the
/// system said so, and one it failed to stop still runs, for a later stop.
final class CaptureLifecycle {
  enum State: Equatable {
    case idle, starting, running, stopping, stopped
  }

  /// Asks the system and hands what it answers to the closure given.
  typealias Request = (@escaping (Error?) -> Void) -> Void

  private let startStream: Request
  private let stopStream: Request
  private let provesStopped: (Error) -> Bool
  private let onEnded: (ShareEnd, Bool) -> Void

  private(set) var state = State.idle
  private var stopWanted = false
  private var waiting: [(Bool) -> Void] = []

  /// Whether the owner knows the capture is over: it stopped it, or was
  /// told.
  private var closed = false

  /// [onEnded] is called once when the system ends a capture its owner has
  /// not stopped, with why and whether it captures nothing any more.
  init(
    start: @escaping Request,
    stop: @escaping Request,
    provesStopped: @escaping (Error) -> Bool,
    onEnded: @escaping (ShareEnd, Bool) -> Void
  ) {
    startStream = start
    stopStream = stop
    self.provesStopped = provesStopped
    self.onEnded = onEnded
  }

  func start(completion: @escaping (CaptureStart) -> Void) {
    guard state == .idle else {
      completion(.ended)
      return
    }
    state = .starting
    startStream { error in
      guard self.state == .starting else {
        completion(.ended)
        return
      }
      if let error {
        self.closed = true
        self.finish()
        completion(.failed(error))
        return
      }
      self.state = .running
      guard self.stopWanted else {
        completion(.started)
        return
      }
      self.askToStop()
      completion(.ended)
    }
  }

  /// [completion] is told whether nothing is captured any more.
  func stop(completion: @escaping (Bool) -> Void) {
    closed = true
    wind(down: completion)
  }

  /// The system stopped the stream.
  func systemStopped(_ error: Error) {
    finish()
    guard !closed else { return }
    closed = true
    onEnded(ShareEnd(error), true)
  }

  /// What was shared is gone, which the system may tell without stopping
  /// the stream.
  func sourceWentAway() {
    guard !closed, state == .starting || state == .running else { return }
    closed = true
    wind { stopped in self.onEnded(.ended, stopped) }
  }

  private func wind(down waiter: @escaping (Bool) -> Void) {
    switch state {
    case .idle:
      state = .stopped
      waiter(true)
    case .stopped:
      waiter(true)
    case .starting:
      stopWanted = true
      waiting.append(waiter)
    case .running:
      waiting.append(waiter)
      askToStop()
    case .stopping:
      waiting.append(waiter)
    }
  }

  private func askToStop() {
    state = .stopping
    stopStream { error in
      // The system may have told that it stopped the stream first.
      guard self.state == .stopping else { return }
      if let error, !self.provesStopped(error) {
        self.state = .running
        self.answer(false)
      } else {
        self.finish()
      }
    }
  }

  private func finish() {
    state = .stopped
    answer(true)
  }

  private func answer(_ stopped: Bool) {
    let waiters = waiting
    waiting = []
    waiters.forEach { $0(stopped) }
  }
}
