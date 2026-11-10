import Foundation
import ScreenCaptureKit

/// Why a share is over, or was not captured, by what the system's error
/// says of it.
enum ShareEnd: String, Equatable {
  /// Nothing went wrong: the user stopped sharing at the menu bar
  /// (`userStopped`), what was shared is not there any more, as when its app
  /// quit (`noCaptureSource`), or the system stopped the stream.
  case ended

  /// The system does not let the app record the screen.
  case denied
  case failed

  init(_ error: Error) {
    let error = error as NSError
    guard
      error.domain == SCStreamErrorDomain,
      let code = SCStreamError.Code(rawValue: error.code)
    else {
      self = .failed
      return
    }
    switch code {
    case .userDeclined:
      self = .denied
    case .userStopped, .noCaptureSource, .systemStoppedStream:
      self = .ended
    default:
      self = .failed
    }
  }

  /// Why a capture did not start: nothing was shared yet that could have
  /// ended.
  static func refusal(_ error: Error) -> ShareEnd {
    ShareEnd(error) == .denied ? .denied : .failed
  }

  /// Whether a stream that was running and could not be stopped for
  /// [error] captures nothing: the system refuses to stop only a stream
  /// that is not running.
  static func provesStopped(_ error: Error) -> Bool {
    let error = error as NSError
    return error.domain == SCStreamErrorDomain
      && error.code == SCStreamError.Code.attemptToStopStreamState.rawValue
  }
}
