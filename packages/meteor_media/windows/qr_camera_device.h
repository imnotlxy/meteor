#ifndef METEOR_MEDIA_QR_CAMERA_DEVICE_H_
#define METEOR_MEDIA_QR_CAMERA_DEVICE_H_

#include <memory>
#include <string>

#include "qr_capture.h"

namespace meteor_media {

// The camera at `symbolic_link`, read with Media Foundation's source reader
// in its asynchronous mode, so that a read can be cancelled: a camera that
// never sends a frame is let go of as soon as the capture is closed.
std::unique_ptr<CaptureDevice> CameraDevice(std::wstring symbolic_link);

}  // namespace meteor_media

#endif  // METEOR_MEDIA_QR_CAMERA_DEVICE_H_
