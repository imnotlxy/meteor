import Dispatch

/// A frame's luma plane where the camera wrote it.
struct LumaPlane {
  let base: UnsafeRawPointer
  let length: Int
  let width: Int
  let height: Int
  let stride: Int
}

/// Where the frames go: the hub's decoder, which copies a plane only when
/// it is free to read it and never makes the camera wait.
protocol QrFrameDecoder {
  func offer(_ plane: LumaPlane)

  /// Gives the decoder up; called once, after the last [offer].
  func release()
}

/// The decoder an open camera holds for as long as frames may still reach
/// it, past the session's own close: it is released once, behind the last
/// frame offered to it, and frames that come after are dropped.
///
/// [frame] is called on [queue], which runs one task at a time.
final class ScanFrames {
  private let queue: DispatchQueue
  private let onFirstFrame: (_ width: Int, _ height: Int) -> Void

  /// Nil once released. Only [queue] reads and clears it.
  private var decoder: QrFrameDecoder?
  private var sawFrame = false

  init(
    decoder: QrFrameDecoder,
    queue: DispatchQueue,
    onFirstFrame: @escaping (_ width: Int, _ height: Int) -> Void
  ) {
    self.decoder = decoder
    self.queue = queue
    self.onFirstFrame = onFirstFrame
  }

  /// A frame of [width] by [height] arrived, with its luma plane unless it
  /// has none to read. False once closed, when nothing is to be done with
  /// it.
  func frame(width: Int, height: Int, luma: LumaPlane?) -> Bool {
    guard let decoder else {
      return false
    }
    if let luma {
      decoder.offer(luma)
    }
    if !sawFrame {
      sawFrame = true
      onFirstFrame(width, height)
    }
    return true
  }

  /// Called once, from anywhere but [queue]. The decoder is released
  /// behind whatever frame [queue] still handles, and ahead of any that
  /// arrives late; [then] runs on [queue] right after, when no frame is
  /// handled any more.
  func close(then: @escaping () -> Void = {}) {
    queue.async {
      self.decoder?.release()
      self.decoder = nil
      then()
    }
  }
}
