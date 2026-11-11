/// Where a camera points, as far as the device knows.
enum CameraFacing {
  case back
  case front
  case unknown
}

/// One camera found, by what decides whether and how the scanner offers it.
struct CameraCandidate {
  let facing: CameraFacing

  /// Part of the device rather than plugged in or nearby.
  let isBuiltIn: Bool
  let uniqueID: String
}

/// One of the cameras the scanner offers, by its place in the list found.
/// [name] stays the same across lookups, so the scanner opens the same
/// camera again after the app returns from the background.
struct QrCameraChoice: Equatable {
  let index: Int
  let name: String

  /// The preview is mirrored, as the user expects of a camera facing them.
  let facesUser: Bool

  /// One camera facing away, which is the one to aim at a code and so
  /// comes first, one facing the user, and every other one, such as those
  /// plugged in or an iPhone used as the Mac's camera. A Mac's own camera
  /// faces the user whatever position it reports. The camera the system
  /// prefers, where it has a preference, comes first of all.
  static func among(_ cameras: [CameraCandidate], preferred: String? = nil) -> [QrCameraChoice] {
    let back = cameras.firstIndex { $0.facing == .back }
    let front = cameras.firstIndex { $0.facing == .front }
    var choices: [QrCameraChoice] = []
    if let back {
      choices.append(QrCameraChoice(index: back, name: "back", facesUser: false))
    }
    if let front {
      choices.append(QrCameraChoice(index: front, name: "front", facesUser: true))
    }
    for (index, camera) in cameras.enumerated() where camera.facing == .unknown {
      choices.append(
        QrCameraChoice(index: index, name: camera.uniqueID, facesUser: camera.isBuiltIn)
      )
    }
    if let preferred,
      let first = choices.firstIndex(where: { cameras[$0.index].uniqueID == preferred })
    {
      choices.insert(choices.remove(at: first), at: 0)
    }
    return choices
  }
}
