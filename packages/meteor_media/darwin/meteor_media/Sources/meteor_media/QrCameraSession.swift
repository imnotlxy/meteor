import AVFoundation
#if os(iOS)
import Flutter
#elseif os(macOS)
import FlutterMacOS
#endif

/// One open camera: AVFoundation hands each frame to a queue of its own,
/// where its luma plane goes to the hub's decoder and the frame itself, as
/// it is, becomes the preview texture's picture. Late frames are dropped,
/// and the decoder takes one only when it is free, so nothing queues up
/// behind a slow read and no frame is copied on the way.
///
/// Everything but the frames and the capture session's own start and stop
/// runs on the main thread.
final class QrCameraSession: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
  private let device: AVCaptureDevice
  private let textures: FlutterTextureRegistry
  private let texture: PreviewTexture
  private let capture = AVCaptureSession()
  private let output = AVCaptureVideoDataOutput()
  private let sessionQueue = DispatchQueue(label: "cc.lxy.meteor.qr_camera.session")
  private let frameQueue: DispatchQueue
  private let progress: ScanProgress
  private let frames: ScanFrames
  private var rotation: AVCaptureDevice.RotationCoordinator?
  private var rotationObservation: NSKeyValueObservation?
  private var observers: [NSObjectProtocol] = []
  private var isClosed = false

  let textureId: Int64

  init(
    device: AVCaptureDevice,
    facesUser: Bool,
    decoder: QrFrameDecoder,
    textures: FlutterTextureRegistry,
    emit: @escaping (ScanEvent) -> Void
  ) {
    self.device = device
    self.textures = textures
    let progress = ScanProgress(facesUser: facesUser, emit: emit)
    let frameQueue = DispatchQueue(label: "cc.lxy.meteor.qr_camera.frames")
    let texture = PreviewTexture()
    self.progress = progress
    self.frameQueue = frameQueue
    self.texture = texture
    frames = ScanFrames(decoder: decoder, queue: frameQueue) { width, height in
      DispatchQueue.main.async {
        progress.frameArrived(width: width, height: height)
      }
    }
    textureId = textures.register(texture)
    super.init()
  }

  /// [previewLayer] is where the preview shows, which decides how it is
  /// turned.
  func start(previewLayer: CALayer?) {
    observe()
    let rotation = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: previewLayer)
    self.rotation = rotation
    rotationObservation = rotation.observe(
      \.videoRotationAngleForHorizonLevelPreview,
      options: [.initial, .new]
    ) { [weak self] rotation, _ in
      let degrees = Double(rotation.videoRotationAngleForHorizonLevelPreview)
      // Delivered on the main queue, but the first one comes right here.
      if Thread.isMainThread {
        self?.progress.rotated(degrees)
      } else {
        DispatchQueue.main.async {
          self?.progress.rotated(degrees)
        }
      }
    }
    sessionQueue.async {
      do {
        try self.configure()
      } catch {
        DispatchQueue.main.async {
          self.progress.fail(QrCameraProblem.of(error))
        }
        return
      }
      self.capture.startRunning()
    }
  }

  private func configure() throws {
    let input = try AVCaptureDeviceInput(device: device)
    capture.beginConfiguration()
    defer { capture.commitConfiguration() }
    guard CameraInput.add(input, to: capture), capture.canAddOutput(output) else {
      throw CannotCapture()
    }
    output.alwaysDiscardsLateVideoFrames = true
    // Flutter's texture shows both kinds of two-plane YUV, whose first plane
    // is the luma the decoder reads.
    let fullRange = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
    let format =
      output.availableVideoPixelFormatTypes.contains(fullRange)
      ? fullRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: format]
    output.setSampleBufferDelegate(self, queue: frameQueue)
    capture.addOutput(output)
    if let connection = output.connection(with: .video) {
      SensorConnection.keepAsSensorLies(connection)
    }
    focusNearby()
  }

  /// Codes are held close; the focus range is only a hint, so the camera
  /// is used as it is when it takes none.
  private func focusNearby() {
    guard (try? device.lockForConfiguration()) != nil else {
      return
    }
    defer { device.unlockForConfiguration() }
    if device.isFocusModeSupported(.continuousAutoFocus) {
      device.focusMode = .continuousAutoFocus
    }
    #if os(iOS)
    if device.isAutoFocusRangeRestrictionSupported {
      device.autoFocusRangeRestriction = .near
    }
    #endif
  }

  private func observe() {
    let center = NotificationCenter.default
    observers = [
      center.addObserver(
        forName: AVCaptureSession.wasInterruptedNotification,
        object: capture,
        queue: .main
      ) { [weak self] notification in
        #if os(iOS)
        let reason = (notification.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int)
          .flatMap(AVCaptureSession.InterruptionReason.init(rawValue:))
        if let problem = QrCameraProblem.of(interruption: reason) {
          self?.progress.fail(problem)
        }
        #elseif os(macOS)
        self?.progress.fail(QrCameraProblem.ofInterruption)
        #endif
      },
      center.addObserver(
        forName: AVCaptureSession.runtimeErrorNotification,
        object: capture,
        queue: .main
      ) { [weak self] notification in
        let error = notification.userInfo?[AVCaptureSessionErrorKey] as? Error
        self?.progress.fail(error.map(QrCameraProblem.of) ?? .failed)
      },
      center.addObserver(
        forName: AVCaptureDevice.wasDisconnectedNotification,
        object: device,
        queue: .main
      ) { [weak self] _ in
        self?.progress.fail(.noCamera)
      },
    ]
  }

  func captureOutput(
    _ output: AVCaptureOutput,
    didOutput sampleBuffer: CMSampleBuffer,
    from connection: AVCaptureConnection
  ) {
    guard let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else {
      return
    }
    CVPixelBufferLockBaseAddress(pixels, .readOnly)
    let isOpen = frames.frame(
      width: CVPixelBufferGetWidth(pixels),
      height: CVPixelBufferGetHeight(pixels),
      luma: Self.luma(of: pixels)
    )
    CVPixelBufferUnlockBaseAddress(pixels, .readOnly)
    guard isOpen else {
      return
    }
    texture.show(pixels)
    textures.textureFrameAvailable(textureId)
  }

  /// Only while its base address is locked.
  private static func luma(of pixels: CVPixelBuffer) -> LumaPlane? {
    guard
      CVPixelBufferIsPlanar(pixels),
      let base = CVPixelBufferGetBaseAddressOfPlane(pixels, 0)
    else {
      return nil
    }
    let stride = CVPixelBufferGetBytesPerRowOfPlane(pixels, 0)
    let height = CVPixelBufferGetHeightOfPlane(pixels, 0)
    return LumaPlane(
      base: UnsafeRawPointer(base),
      length: stride * height,
      width: CVPixelBufferGetWidthOfPlane(pixels, 0),
      height: height,
      stride: stride
    )
  }

  func close() {
    guard !isClosed else {
      return
    }
    isClosed = true
    progress.close()
    observers.forEach(NotificationCenter.default.removeObserver)
    observers = []
    rotationObservation?.invalidate()
    rotationObservation = nil
    rotation = nil
    sessionQueue.async { [capture, frames, textures, texture, textureId] in
      capture.stopRunning()
      // The texture goes once no frame can show in it any more.
      frames.close {
        DispatchQueue.main.async {
          textures.unregisterTexture(textureId)
          texture.clear()
        }
      }
    }
  }
}

/// The camera and the session cannot run together, which leaves nothing
/// more specific to tell than that it failed.
private struct CannotCapture: Error {}

/// The newest frame, for Flutter to draw when it next paints the texture.
final class PreviewTexture: NSObject, FlutterTexture {
  private let lock = NSLock()
  private var latest: CVPixelBuffer?

  func show(_ pixels: CVPixelBuffer) {
    lock.withLock { latest = pixels }
  }

  func clear() {
    lock.withLock { latest = nil }
  }

  func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
    lock.withLock { latest.map(Unmanaged.passRetained) }
  }
}
