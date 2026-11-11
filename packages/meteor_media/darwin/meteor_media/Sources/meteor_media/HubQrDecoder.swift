/// The hub's decoder through the C functions Dart hands over with its
/// handle (`meteor_qr::ffi`), as the plugin does not link the hub itself.
struct HubQrDecoder: QrFrameDecoder {
  private typealias Offer = @convention(c) (
    UnsafeRawPointer?, UnsafeRawPointer?, Int, UInt32, UInt32, Int
  ) -> Bool
  private typealias Release = @convention(c) (UnsafeRawPointer?) -> Void

  private let handle: UnsafeRawPointer
  private let offerFrame: Offer
  private let releaseHandle: Release

  /// Nil unless all three addresses are set.
  init?(handle: Int, offer: Int, release: Int) {
    guard
      let handle = UnsafeRawPointer(bitPattern: handle),
      let offer = UnsafeRawPointer(bitPattern: offer),
      let release = UnsafeRawPointer(bitPattern: release)
    else {
      return nil
    }
    self.handle = handle
    offerFrame = unsafeBitCast(offer, to: Offer.self)
    releaseHandle = unsafeBitCast(release, to: Release.self)
  }

  func offer(_ plane: LumaPlane) {
    _ = offerFrame(
      handle,
      plane.base,
      plane.length,
      UInt32(clamping: plane.width),
      UInt32(clamping: plane.height),
      plane.stride
    )
  }

  func release() {
    releaseHandle(handle)
  }
}
