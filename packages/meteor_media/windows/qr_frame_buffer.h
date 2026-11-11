#ifndef METEOR_MEDIA_QR_FRAME_BUFFER_H_
#define METEOR_MEDIA_QR_FRAME_BUFFER_H_

// Where an NV12 frame of Media Foundation lies in its buffer, and reading
// it there without a copy. Needs Media Foundation's platform only, not a
// camera, so that `checks/main.cpp` can test it on buffers of its own.

#include <mfapi.h>
#include <mfidl.h>
#include <wrl/client.h>

#include <cstdint>

#include "qr_camera_logic.h"
#include "qr_capture.h"

namespace meteor_media {

// How the frames of a media type lie in their buffers.
struct FrameLayout {
  // Rows of the luma plane, which the chroma plane follows.
  uint32_t rows = 0;
  // Bytes per row of a buffer that does not say.
  int64_t stride = 0;
  FrameRegion region{};
  YuvMatrix matrix{};
};

// Fails with MF_E_INVALIDMEDIATYPE for a type no frame can be read of:
// without a size, NV12 bottom-up, or with an aperture outside the frame.
HRESULT ReadLayout(IMFMediaType* type, FrameLayout* layout);

// A sample's NV12 frame, locked where it lies until this is destroyed.
class LockedNv12 {
 public:
  LockedNv12() = default;
  ~LockedNv12();

  LockedNv12(const LockedNv12&) = delete;
  LockedNv12& operator=(const LockedNv12&) = delete;

  // Takes the row pitch from the buffer when it is a 2D one, from `layout`
  // otherwise. Fails with MF_E_BUFFERTOOSMALL for a buffer that does not
  // hold every byte of the frame by that pitch, so a frame is never read
  // past its buffer or silently skipped.
  HRESULT Lock(IMFSample* sample, const FrameLayout& layout);

  const Nv12Frame& frame() const { return frame_; }

 private:
  Microsoft::WRL::ComPtr<IMFMediaBuffer> buffer_;
  Microsoft::WRL::ComPtr<IMF2DBuffer2> buffer_2d_;
  bool locked_ = false;
  Nv12Frame frame_{};
};

}  // namespace meteor_media

#endif  // METEOR_MEDIA_QR_FRAME_BUFFER_H_
