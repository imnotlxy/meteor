enum ScanEvent: Equatable {
  case started(PreviewOrientation)
  case failed(QrCameraProblem)
}

/// What one open camera tells Dart, from what AVFoundation reports: started
/// once a frame arrived and the preview's turn is known, started again
/// whenever that turn changes, and failed once, after which, as after
/// [close], nothing more. Used on the main thread only.
final class ScanProgress {
  private let facesUser: Bool
  private let emit: (ScanEvent) -> Void
  private var frameSize: (width: Int, height: Int)?
  private var rotationDegrees: Double?
  private var reported: PreviewOrientation?
  private var hasEnded = false

  init(facesUser: Bool, emit: @escaping (ScanEvent) -> Void) {
    self.facesUser = facesUser
    self.emit = emit
  }

  func frameArrived(width: Int, height: Int) {
    guard frameSize == nil else {
      return
    }
    frameSize = (width, height)
    report()
  }

  func rotated(_ degrees: Double) {
    rotationDegrees = degrees
    report()
  }

  func fail(_ problem: QrCameraProblem) {
    guard !hasEnded else {
      return
    }
    hasEnded = true
    emit(.failed(problem))
  }

  func close() {
    hasEnded = true
  }

  private func report() {
    guard !hasEnded, let frameSize, let rotationDegrees else {
      return
    }
    let orientation = PreviewOrientation.of(
      bufferWidth: frameSize.width,
      bufferHeight: frameSize.height,
      rotationDegrees: rotationDegrees,
      facesUser: facesUser
    )
    guard orientation != reported else {
      return
    }
    reported = orientation
    emit(.started(orientation))
  }
}
