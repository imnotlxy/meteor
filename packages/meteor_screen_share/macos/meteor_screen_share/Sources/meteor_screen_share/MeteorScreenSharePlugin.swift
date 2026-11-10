import Cocoa
import FlutterMacOS
import ScreenCaptureKit
import WebRTC
import flutter_webrtc

/// Shares what the user picks at the system's content sharing picker, for
/// the `cc.lxy.meteor/screen_share` channel. Dart numbers the shares; each
/// is asked for at the picker, then captured into a video track of
/// flutter_webrtc's plugin, and ends when Dart closes it or the system
/// stops capturing. [ShareDesk] keeps them.
///
/// The engine does not tell a macOS plugin that it goes away, so the shares
/// end with the plugin itself, with the app, and when Dart starts anew.
public final class MeteorScreenSharePlugin: NSObject, FlutterPlugin {
  public static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: "cc.lxy.meteor/screen_share",
      binaryMessenger: registrar.messenger
    )
    let plugin = MeteorScreenSharePlugin(channel: channel, messenger: registrar.messenger)
    registrar.addMethodCallDelegate(plugin, channel: channel)
    registrar.addApplicationDelegate(plugin)
  }

  private let desk: ShareDesk<SCContentFilter, TrackCapture>
  private let watch: PickerWatch

  private init(channel: FlutterMethodChannel, messenger: FlutterBinaryMessenger) {
    let picker = SCContentSharingPicker.shared
    let watch = PickerWatch()
    self.watch = watch
    desk = ShareDesk(
      picker: SharePicker(
        watch: { picker.add(watch) },
        unwatch: { picker.remove(watch) },
        setActive: { picker.isActive = $0 },
        present: {
          var configuration = SCContentSharingPickerConfiguration()
          configuration.allowedPickerModes = [.singleDisplay, .singleWindow]
          picker.defaultConfiguration = configuration
          picker.present()
        }
      ),
      makeCapture: { filter, onEnded in
        TrackCapture(filter: filter, messenger: messenger, onEnded: onEnded)
      },
      tell: { event in
        switch event {
        case .picked(let share, let pick):
          channel.invokeMethod("picked", arguments: ["share": share, "pick": pick.rawValue])
        case .ended(let share, let end):
          channel.invokeMethod("ended", arguments: ["share": share, "reason": end.rawValue])
        }
      }
    )
    super.init()
    watch.desk = desk
  }

  deinit {
    desk.shutDown()
  }

  public func handleWillTerminate(_ notification: Notification) {
    desk.shutDown()
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let share = (call.arguments as? [String: Any])?["share"] as? Int
    switch (call.method, share) {
    case ("forget", _):
      desk.forget()
      result(nil)
    case ("open", let share?):
      desk.open(share)
      result(nil)
    case ("capture", let share?):
      desk.capture(share) { answer in
        switch answer {
        case .started(let capture):
          result(capture.register())
        case .refused(let why):
          result(FlutterError(code: why.rawValue, message: "The share is not captured", details: nil))
        }
      }
    case ("close", let share?):
      desk.close(share)
      result(nil)
    case ("openSettings", _):
      if let settings = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
      ) {
        NSWorkspace.shared.open(settings)
      }
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }
}

/// Hands what the user does at the picker to the desk. Not the plugin
/// itself, which the picker would keep from going away.
private final class PickerWatch: NSObject, SCContentSharingPickerObserver {
  weak var desk: ShareDesk<SCContentFilter, TrackCapture>?

  func contentSharingPicker(
    _ picker: SCContentSharingPicker,
    didUpdateWith filter: SCContentFilter,
    for stream: SCStream?
  ) {
    DispatchQueue.main.async {
      guard let desk = self.desk else { return }
      if let stream {
        // The user picked something else for a share that is on.
        desk.captures.first { $0.captures(stream) }?.update(filter)
      } else {
        desk.picked(filter)
      }
    }
  }

  func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
    DispatchQueue.main.async {
      if stream == nil { self.desk?.cancelled() }
    }
  }

  func contentSharingPickerStartDidFailWithError(_ error: Error) {
    DispatchQueue.main.async { self.desk?.pickerFailed(error) }
  }
}

/// The capture of one share, and the video track of flutter_webrtc's plugin
/// its frames go to.
private final class TrackCapture: ShareCapture {
  private let screen: ScreenCapture
  private let factory: RTCPeerConnectionFactory
  private let streams: NSMutableDictionary
  private let tracks: NSMutableDictionary
  private let stopHandlers: NSMutableDictionary
  private let source: RTCVideoSource
  private let processing: VideoProcessingAdapter
  private var registered: (stream: String, track: String)?

  /// `nil` when flutter_webrtc's plugin is not set up to take a track.
  init?(
    filter: SCContentFilter,
    messenger: FlutterBinaryMessenger,
    onEnded: @escaping (ShareEnd, Bool) -> Void
  ) {
    let ownEngine = (messenger as? NSObject & FlutterBinaryMessenger)
      .flatMap(FlutterWebRTCPlugin.instance(for:))
    guard
      let webrtc = ownEngine ?? FlutterWebRTCPlugin.sharedSingleton(),
      let factory = webrtc.peerConnectionFactory,
      let streams = webrtc.localStreams,
      let tracks = webrtc.localTracks,
      let stopHandlers = webrtc.videoCapturerStopHandlers
    else { return nil }
    self.factory = factory
    self.streams = streams
    self.tracks = tracks
    self.stopHandlers = stopHandlers
    source = factory.videoSource(forScreenCast: true)
    processing = VideoProcessingAdapter(rtcVideoSource: source)
    screen = ScreenCapture(filter: filter, sink: processing, onEnded: onEnded)
  }

  func start(completion: @escaping (CaptureStart) -> Void) {
    screen.start(completion: completion)
  }

  func stop(completion: @escaping (Bool) -> Void) {
    screen.stop(completion: completion)
  }

  func captures(_ stream: SCStream) -> Bool { screen.capturedStream === stream }

  func update(_ filter: SCContentFilter) { screen.update(filter) }

  /// Hands the track to flutter_webrtc's plugin, where Dart finds it as a
  /// local stream; returns what Dart needs to do so.
  func register() -> [String: Any] {
    let streamId = UUID().uuidString
    let trackId = UUID().uuidString
    let stream = factory.mediaStream(withStreamId: streamId)
    let track = factory.videoTrack(with: source, trackId: trackId)
    stream.addVideoTrack(track)
    streams[streamId] = stream
    tracks[trackId] = LocalVideoTrack(track: track, videoProcessing: processing)
    // flutter_webrtc calls this when Dart stops the track.
    let screen = screen
    let stop: @convention(block) (@escaping () -> Void) -> Void = { done in
      screen.stop { _ in done() }
    }
    stopHandlers[trackId] = unsafeBitCast(stop, to: AnyObject.self)
    registered = (streamId, trackId)
    return [
      "streamId": streamId,
      "trackId": trackId,
      "width": screen.size.width,
      "height": screen.size.height,
    ]
  }

  func release() {
    guard let registered else { return }
    self.registered = nil
    stopHandlers.removeObject(forKey: registered.track)
    tracks.removeObject(forKey: registered.track)
    streams.removeObject(forKey: registered.stream)
  }
}
