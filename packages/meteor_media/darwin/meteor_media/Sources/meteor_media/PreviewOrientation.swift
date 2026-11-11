/// How Dart lays out the preview texture: the picture's size once upright,
/// the clockwise quarter turns that make the texture upright on the display
/// as it is turned now, and whether to mirror it afterwards, as a camera
/// facing the user is expected to.
struct PreviewOrientation: Equatable {
  let width: Int
  let height: Int
  let quarterTurns: Int
  let mirrored: Bool

  /// The texture holds frames as the sensor lies, which turned clockwise by
  /// [rotationDegrees] are level on the display, as AVFoundation works it
  /// out for the view showing them. Its turn is always a multiple of 90
  /// degrees for a preview.
  static func of(
    bufferWidth: Int,
    bufferHeight: Int,
    rotationDegrees: Double,
    facesUser: Bool
  ) -> PreviewOrientation {
    let quarterTurns = (Int((rotationDegrees / 90).rounded()) % 4 + 4) % 4
    let isSideways = quarterTurns % 2 == 1
    return PreviewOrientation(
      width: isSideways ? bufferHeight : bufferWidth,
      height: isSideways ? bufferWidth : bufferHeight,
      quarterTurns: quarterTurns,
      mirrored: facesUser
    )
  }
}
