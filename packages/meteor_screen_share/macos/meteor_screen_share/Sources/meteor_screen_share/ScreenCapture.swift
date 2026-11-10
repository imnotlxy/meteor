import CoreMedia
import Foundation
import ScreenCaptureKit
import WebRTC

/// Captures what the user picked at the system's picker and hands the
/// frames to WebRTC, until it is stopped, the system ends it, as it does
/// when the app of the shared window quits, the display goes away or the
/// user stops sharing from the menu bar, or the system reports the stream
/// inactive.
///
/// A shared window that is closed while its app runs on, or minimized, only
/// suspends the capture: the system keeps the window for the stream, calls
/// neither delegate method and goes on showing it as shared.
///
/// [CaptureLifecycle] decides when the stream is started and stopped.
final class ScreenCapture: NSObject, SCStreamDelegate, SCStreamOutput {
  /// Enough for text to scroll smoothly, at a bit rate a call can afford.
  private static let framesPerSecond: CMTimeScale = 15

  private let frames = DispatchQueue(label: "cc.lxy.meteor.screen-share.frames")
  private let capturer: RTCVideoCapturer
  private let sink: RTCVideoCapturerDelegate

  /// Kept for as long as the capture is, so that a stream the system failed
  /// to stop can be stopped later.
  private var stream: SCStream!

  /// Only used on the main thread.
  private var lifecycle: CaptureLifecycle!

  /// Only read and written on [frames] once the stream runs.
  private var frameSize: PixelSize

  /// [onEnded] is called on the main thread, once, when the system ends the
  /// capture, with whether it captures nothing any more, and never after
  /// [stop].
  init(
    filter: SCContentFilter,
    sink: RTCVideoCapturerDelegate,
    onEnded: @escaping (ShareEnd, Bool) -> Void
  ) {
    self.sink = sink
    capturer = RTCVideoCapturer(delegate: sink)
    size = Self.frameSize(of: filter)
    frameSize = size
    super.init()
    let stream = SCStream(
      filter: filter,
      configuration: Self.configuration(frameSize),
      delegate: self
    )
    self.stream = stream
    lifecycle = CaptureLifecycle(
      start: { [unowned self] started in
        do {
          try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.frames)
        } catch {
          started(error)
          return
        }
        stream.startCapture { error in
          DispatchQueue.main.async { started(error) }
        }
      },
      stop: { stopped in
        stream.stopCapture { error in
          DispatchQueue.main.async { stopped(error) }
        }
      },
      provesStopped: ShareEnd.provesStopped,
      onEnded: onEnded
    )
  }

  /// The size of the frames the capture starts with.
  let size: PixelSize

  var capturedStream: SCStream { stream }

  private static func frameSize(of filter: SCContentFilter) -> PixelSize {
    CaptureGeometry.frameSize(
      content: filter.contentRect.size,
      scale: CGFloat(filter.pointPixelScale)
    )
  }

  private static func configuration(_ size: PixelSize) -> SCStreamConfiguration {
    let configuration = SCStreamConfiguration()
    configuration.width = size.width
    configuration.height = size.height
    configuration.minimumFrameInterval = CMTime(value: 1, timescale: framesPerSecond)
    configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    configuration.showsCursor = true
    return configuration
  }

  /// [completion] is called on the main thread.
  func start(completion: @escaping (CaptureStart) -> Void) {
    lifecycle.start(completion: completion)
  }

  /// Captures what [filter] names from now on, as when the user picks
  /// something else for the share at the system's picker.
  func update(_ filter: SCContentFilter) {
    guard lifecycle.state == .running else { return }
    let size = Self.frameSize(of: filter)
    let stream: SCStream = stream
    stream.updateContentFilter(filter) { _ in }
    frames.async {
      guard size != self.frameSize else { return }
      self.frameSize = size
      stream.updateConfiguration(Self.configuration(size)) { _ in }
    }
  }

  /// [completion] is called on the main thread, with whether nothing is
  /// captured any more.
  func stop(completion: @escaping (Bool) -> Void) {
    lifecycle.stop(completion: completion)
  }

  func stream(_ stream: SCStream, didStopWithError error: Error) {
    DispatchQueue.main.async { self.lifecycle.systemStopped(error) }
  }

  func streamDidBecomeInactive(_ stream: SCStream) {
    DispatchQueue.main.async { self.lifecycle.sourceWentAway() }
  }

  func stream(
    _ stream: SCStream,
    didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
    of type: SCStreamOutputType
  ) {
    guard
      type == .screen,
      sampleBuffer.isValid,
      let attachments = CMSampleBufferGetSampleAttachmentsArray(
        sampleBuffer,
        createIfNecessary: false
      ) as? [[SCStreamFrameInfo: Any]],
      let info = attachments.first,
      FrameContent.isComplete(info),
      let pixels = sampleBuffer.imageBuffer
    else { return }

    let buffer = PixelSize(
      width: CVPixelBufferGetWidth(pixels),
      height: CVPixelBufferGetHeight(pixels)
    )
    let plan = FramePlan(content: FrameContent(info), buffer: buffer, asked: frameSize)
    if let wanted = plan.ask {
      frameSize = wanted
      stream.updateConfiguration(Self.configuration(wanted)) { _ in }
    }
    let frameBuffer: RTCCVPixelBuffer
    if let crop = plan.crop {
      frameBuffer = RTCCVPixelBuffer(
        pixelBuffer: pixels,
        adaptedWidth: Int32(crop.width),
        adaptedHeight: Int32(crop.height),
        cropWidth: Int32(crop.width),
        cropHeight: Int32(crop.height),
        cropX: Int32(crop.x),
        cropY: Int32(crop.y)
      )
    } else {
      frameBuffer = RTCCVPixelBuffer(pixelBuffer: pixels)
    }
    let time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
    sink.capturer(
      capturer,
      didCapture: RTCVideoFrame(
        buffer: frameBuffer,
        rotation: ._0,
        timeStampNs: Int64(CMTimeGetSeconds(time) * Double(NSEC_PER_SEC))
      )
    )
  }
}
