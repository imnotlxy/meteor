import AVFoundation

/// What [CameraAccess] asks of the system.
protocol CameraAccessHost: AnyObject {
  var hasCamera: Bool { get }
  var status: AVAuthorizationStatus { get }

  /// Asks the user, answering on the main thread.
  func request(_ answered: @escaping (Bool) -> Void)
}

/// Whether the scanner may use the camera, asking the user once when they
/// have not answered yet. A device without a camera is not asked about one.
/// Used on the main thread only.
final class CameraAccess {
  enum Outcome: Equatable {
    case granted

    /// Once the user said no, the system never asks again: only its
    /// settings let them change their mind.
    case refused(QrCameraProblem, askInSettings: Bool)
  }

  private weak var host: CameraAccessHost?
  private var waiting: [(Outcome) -> Void]?

  init(host: CameraAccessHost) {
    self.host = host
  }

  /// Whether there is a camera at all. Neither what the user answered nor
  /// whether they did matters: a refusal is the scanner's to explain.
  var isPresent: Bool {
    host?.hasCamera ?? false
  }

  func ask(_ done: @escaping (Outcome) -> Void) {
    guard let host else {
      done(.refused(.failed, askInSettings: false))
      return
    }
    guard host.hasCamera else {
      done(.refused(.noCamera, askInSettings: false))
      return
    }
    switch host.status {
    case .authorized:
      done(.granted)
    case .denied:
      done(.refused(.permissionDenied, askInSettings: true))
    case .restricted:
      done(.refused(.unavailable, askInSettings: false))
    case .notDetermined:
      if waiting != nil {
        waiting?.append(done)
        return
      }
      waiting = [done]
      host.request { granted in
        let answered = self.waiting ?? []
        self.waiting = nil
        let outcome: Outcome =
          granted ? .granted : .refused(.permissionDenied, askInSettings: true)
        answered.forEach { $0(outcome) }
      }
    @unknown default:
      done(.refused(.failed, askInSettings: false))
    }
  }
}
