import AVFoundation

/// What of a capture session decides whether a camera fits in it.
protocol CaptureSessionInputs: AnyObject {
  associatedtype Input
  func canAddInput(_ input: Input) -> Bool
  func addInput(_ input: Input)
  func canSetSessionPreset(_ preset: AVCaptureSession.Preset) -> Bool
  var sessionPreset: AVCaptureSession.Preset { get set }
}

extension AVCaptureSession: CaptureSessionInputs {}

/// Adds the camera to a session, at 1280x720 where the camera has it: enough
/// pixels for a dense code held at arm's length. A session with no camera
/// yet takes any preset, and then refuses a camera without that size, such
/// as one standing upright or one that only has 640x480, so the camera goes
/// in first and the preset follows only if the camera takes it.
enum CameraInput {
  static func add<Session: CaptureSessionInputs>(
    _ input: Session.Input,
    to session: Session
  ) -> Bool {
    guard session.canAddInput(input) else {
      return false
    }
    session.addInput(input)
    if session.canSetSessionPreset(.hd1280x720) {
      session.sessionPreset = .hd1280x720
    }
    return true
  }
}
