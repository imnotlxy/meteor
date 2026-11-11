import AVFoundation
#if os(iOS)
import Flutter
import UIKit
#elseif os(macOS)
import AppKit
import FlutterMacOS
#endif

/// `cc.lxy.meteor/qr_camera`: the cameras of the QR scanner. Dart asks
/// whether there is one, which needs no access, lists them, which asks for
/// camera access, opens one with a handle to the hub's decoder, which the session owns from then on, and hears on the same
/// channel when the preview started or the camera failed.
final class QrCameraChannel: NSObject, CameraAccessHost {
  private let channel: FlutterMethodChannel
  private let textures: FlutterTextureRegistry
  private let previewLayer: () -> CALayer?
  private lazy var access = CameraAccess(host: self)
  private var sessions: [Int: QrCameraSession] = [:]

  /// What the last listing found, which its ids are places in.
  private var listed: [AVCaptureDevice] = []
  private var choices: [Int: QrCameraChoice] = [:]

  /// The channel's handler keeps it for as long as the engine runs.
  static func register(
    messenger: FlutterBinaryMessenger,
    textures: FlutterTextureRegistry,
    previewLayer: @escaping () -> CALayer?
  ) {
    let cameras = QrCameraChannel(
      channel: FlutterMethodChannel(name: "cc.lxy.meteor/qr_camera", binaryMessenger: messenger),
      textures: textures,
      previewLayer: previewLayer
    )
    cameras.channel.setMethodCallHandler(cameras.handle)
  }

  private init(
    channel: FlutterMethodChannel,
    textures: FlutterTextureRegistry,
    previewLayer: @escaping () -> CALayer?
  ) {
    self.channel = channel
    self.textures = textures
    self.previewLayer = previewLayer
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    // A restarted Dart isolate knows nothing of the cameras its predecessor
    // left open.
    case "reset":
      closeAll()
      result(nil)
    case "list":
      list(result: result)
    case "hasCamera":
      result(access.isPresent)
    case "open":
      guard
        let arguments = call.arguments as? [String: Any],
        let session = (arguments["session"] as? NSNumber)?.intValue,
        let camera = (arguments["camera"] as? NSNumber)?.intValue,
        let decoder = (arguments["decoder"] as? NSNumber)?.intValue,
        let offer = (arguments["offer"] as? NSNumber)?.intValue,
        let release = (arguments["release"] as? NSNumber)?.intValue,
        let frames = HubQrDecoder(handle: decoder, offer: offer, release: release)
      else {
        result(FlutterError(code: "invalid_arguments", message: nil, details: nil))
        return
      }
      open(session, camera: camera, decoder: frames, result: result)
    case "close":
      if let session = (call.arguments as? NSNumber)?.intValue {
        sessions.removeValue(forKey: session)?.close()
      }
      result(nil)
    case "openSettings":
      openSettings()
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func list(result: @escaping FlutterResult) {
    access.ask { outcome in
      switch outcome {
      case let .refused(problem, askInSettings):
        result(["problem": problem.rawValue, "askInSettings": askInSettings])
      case .granted:
        let devices = Self.cameras()
        let choices = QrCameraChoice.among(
          devices.map(Self.candidate),
          preferred: Self.preferredCamera()
        )
        self.listed = devices
        self.choices = Dictionary(uniqueKeysWithValues: choices.map { ($0.index, $0) })
        result(["cameras": choices.map { ["id": $0.index, "name": $0.name] }])
      }
    }
  }

  private func open(
    _ id: Int,
    camera index: Int,
    decoder: QrFrameDecoder,
    result: FlutterResult
  ) {
    guard
      listed.indices.contains(index),
      let choice = choices[index],
      listed[index].isConnected
    else {
      decoder.release()
      result(nil)
      failed(id, problem: .noCamera)
      return
    }
    let session = QrCameraSession(
      device: listed[index],
      facesUser: choice.facesUser,
      decoder: decoder,
      textures: textures
    ) { [weak self] event in
      switch event {
      case let .started(orientation):
        self?.channel.invokeMethod(
          "started",
          arguments: [
            "session": id,
            "width": orientation.width,
            "height": orientation.height,
            "quarterTurns": orientation.quarterTurns,
            "mirrored": orientation.mirrored,
          ]
        )
      case let .failed(problem):
        self?.failed(id, problem: problem)
      }
    }
    sessions[id] = session
    result(session.textureId)
    session.start(previewLayer: previewLayer())
  }

  private func failed(_ session: Int, problem: QrCameraProblem) {
    channel.invokeMethod("failed", arguments: ["session": session, "problem": problem.rawValue])
  }

  private func closeAll() {
    sessions.values.forEach { $0.close() }
    sessions = [:]
  }

  private static func discovery() -> AVCaptureDevice.DiscoverySession {
    #if os(iOS)
    let types: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera, .external]
    #elseif os(macOS)
    let types: [AVCaptureDevice.DeviceType] = [
      .builtInWideAngleCamera, .external, .continuityCamera,
    ]
    #endif
    return AVCaptureDevice.DiscoverySession(
      deviceTypes: types,
      mediaType: .video,
      position: .unspecified
    )
  }

  private static func cameras() -> [AVCaptureDevice] {
    discovery().devices
  }

  private static func candidate(_ device: AVCaptureDevice) -> CameraCandidate {
    let facing: CameraFacing =
      switch device.position {
      case .back: .back
      case .front: .front
      default: .unknown
      }
    return CameraCandidate(
      facing: facing,
      isBuiltIn: device.deviceType == .builtInWideAngleCamera,
      uniqueID: device.uniqueID
    )
  }

  /// On a Mac, the camera the user picked for the system, such as an
  /// iPhone nearby; a phone's own preference does not point at a code.
  private static func preferredCamera() -> String? {
    #if os(macOS)
    return AVCaptureDevice.systemPreferredCamera?.uniqueID
    #else
    return nil
    #endif
  }

  private func openSettings() {
    #if os(iOS)
    if let settings = URL(string: UIApplication.openSettingsURLString) {
      UIApplication.shared.open(settings)
    }
    #elseif os(macOS)
    if let settings = URL(
      string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera"
    ) {
      NSWorkspace.shared.open(settings)
    }
    #endif
  }

  var hasCamera: Bool {
    !Self.cameras().isEmpty
  }

  var status: AVAuthorizationStatus {
    AVCaptureDevice.authorizationStatus(for: .video)
  }

  func request(_ answered: @escaping (Bool) -> Void) {
    AVCaptureDevice.requestAccess(for: .video) { granted in
      DispatchQueue.main.async {
        answered(granted)
      }
    }
  }
}
