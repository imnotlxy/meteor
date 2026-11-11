import AVFoundation

/// Why the QR scanner's camera shows no picture, by the names Dart knows.
enum QrCameraProblem: String {
  case permissionDenied
  case noCamera
  case busy
  case unavailable
  case failed

  /// Why a camera could not be opened or stopped running.
  static func of(_ error: Error) -> QrCameraProblem {
    guard let code = (error as? AVError)?.code else {
      return .failed
    }
    switch code {
    case .applicationIsNotAuthorizedToUseDevice:
      return .permissionDenied
    case .deviceAlreadyUsedByAnotherSession, .deviceInUseByAnotherApplication:
      return .busy
    case .deviceNotConnected:
      return .noCamera
    default:
      return .failed
    }
  }

  #if os(iOS)
  /// What an interruption means for the scanner, nil when there is nothing
  /// to tell: the camera stops in the background, which the scanner already
  /// closes it for, and a phone call takes only the microphone, which it
  /// does not use. Someone else holding the camera is told right away, as
  /// nobody knows when they let go of it.
  static func of(interruption reason: AVCaptureSession.InterruptionReason?) -> QrCameraProblem? {
    switch reason {
    case .videoDeviceNotAvailableInBackground, .audioDeviceInUseByAnotherClient:
      return nil
    case .videoDeviceInUseByAnotherClient, .videoDeviceNotAvailableWithMultipleForegroundApps:
      return .busy
    default:
      return .failed
    }
  }
  #elseif os(macOS)
  /// macOS gives no reason; only another application taking the camera for
  /// itself interrupts a session there.
  static let ofInterruption = QrCameraProblem.busy
  #endif
}
