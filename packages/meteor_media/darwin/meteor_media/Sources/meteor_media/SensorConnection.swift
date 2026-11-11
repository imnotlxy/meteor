import AVFoundation

/// The settings of a capture connection that decide how its frames lie.
protocol VideoConnection: AnyObject {
  var automaticallyAdjustsVideoMirroring: Bool { get set }
  var isVideoMirroringSupported: Bool { get }
  var isVideoMirrored: Bool { get set }
  func isVideoRotationAngleSupported(_ videoRotationAngle: CGFloat) -> Bool
  var videoRotationAngle: CGFloat { get set }
}

extension AVCaptureConnection: VideoConnection {}

/// Has a connection hand over frames as the sensor lies, which the preview
/// turns and mirrors in Dart. Whatever AVFoundation would turn or mirror by
/// default, on hardware whose default differs or in a configuration that
/// mirrors, would otherwise come on top of that; and turning the frames
/// here would cost a copy of each.
enum SensorConnection {
  static func keepAsSensorLies(_ connection: VideoConnection) {
    if connection.isVideoRotationAngleSupported(0) {
      connection.videoRotationAngle = 0
    }
    // Setting the mirroring while it is adjusted automatically raises.
    connection.automaticallyAdjustsVideoMirroring = false
    if connection.isVideoMirroringSupported {
      connection.isVideoMirrored = false
    }
  }
}
