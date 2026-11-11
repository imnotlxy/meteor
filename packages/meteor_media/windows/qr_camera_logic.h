#ifndef METEOR_MEDIA_QR_CAMERA_LOGIC_H_
#define METEOR_MEDIA_QR_CAMERA_LOGIC_H_

// What the QR scanner's cameras decide without Media Foundation or Flutter,
// so that `checks/main.cpp` can test it: which cameras to offer and which of
// their formats to read, how a failure reads to Dart, what Dart hears of
// one open camera, which listing Dart opens cameras of, and where a frame's
// picture lies and how it turns into RGBA for the preview.

#include <windows.h>

#include <cstddef>
#include <cstdint>
#include <optional>
#include <string>
#include <utility>
#include <vector>

namespace meteor_media {

// Why there is no picture, by the names Dart knows.
enum class QrCameraProblem {
  kPermissionDenied,
  kNoCamera,
  kBusy,
  kUnavailable,
  kFailed,
};

const char* WireName(QrCameraProblem problem);

// What a failed Media Foundation call means for the scanner. Windows says
// E_ACCESSDENIED when the privacy settings keep the camera from this app,
// and tells a camera that went away, or that another application took for
// itself, by codes of their own.
QrCameraProblem ProblemOf(HRESULT result);

// Where a camera sits on the device, from the panel of its ACPI physical
// location: laptops and tablets say which side their built-in cameras face,
// plugged-in cameras say nothing.
enum class CameraPanel { kUnknown, kFront, kBack };

// Reads the panel out of the `_PLD` buffer Windows keeps as the device's
// DEVPKEY_Device_PhysicalDeviceLocation.
CameraPanel PanelOfPhysicalLocation(const std::vector<uint8_t>& location);

struct FoundCamera {
  std::wstring symbolic_link;
  CameraPanel panel = CameraPanel::kUnknown;
};

// One of the cameras the scanner offers, by its place in the system's list.
struct CameraChoice {
  size_t index;
  // Stays the same across lookups for the same camera, as the view keeps
  // its choice by it.
  std::wstring name;
  // The camera faces the user, so the preview shows them as in a mirror.
  bool mirrored;
};

// The camera facing away first, as that is the one to aim at a code, then
// the one facing the user, then the rest in the system's order.
std::vector<CameraChoice> ChooseCameras(const std::vector<FoundCamera>& found);

// Whether the app offers scanning: only when listing the cameras, which
// opens none of them and so asks nothing of the privacy settings, offers
// one to open.
bool CameraToOffer(HRESULT enumerated, const std::vector<FoundCamera>& found);

// A format a camera offers on its video stream.
struct CaptureFormat {
  bool nv12 = false;
  uint32_t width = 0;
  uint32_t height = 0;
  // Frames per second, zero when the camera does not say.
  double frame_rate = 0;
};

// The format to read: the most pixels up to 1280x720, which reads codes from
// a distance and still converts for the preview within a frame's time, or
// the smallest beyond that; NV12 when there is a choice, as other formats
// pass through Media Foundation's converter first; then the frame rate
// closest to 30 from above. Nothing for no formats at all.
std::optional<size_t> ChooseFormat(const std::vector<CaptureFormat>& formats);

// The YUV to RGB conversion of a frame.
struct YuvMatrix {
  // In 1/256: the luma step and the chroma weights of each primary.
  int luma_scale;
  int luma_offset;
  int red_from_v;
  int green_from_u;
  int green_from_v;
  int blue_from_u;
};

YuvMatrix MatrixFor(bool bt709, bool full_range);

// The part of the frame the camera says is the picture
// (MF_MT_MINIMUM_DISPLAY_APERTURE), with offsets in 1/65536 of a pixel.
struct Aperture {
  int32_t x;
  uint16_t x_fraction;
  int32_t y;
  uint16_t y_fraction;
  int32_t width;
  int32_t height;
};

// The pixels of a frame to show and decode.
struct FrameRegion {
  uint32_t left;
  uint32_t top;
  uint32_t width;
  uint32_t height;
};

// The whole pixels of `aperture`, or of the frame without one. Nothing when
// they are none or lie outside the frame: the frame cannot be read then.
std::optional<FrameRegion> RegionOf(uint32_t frame_width, uint32_t frame_height,
                                    const std::optional<Aperture>& aperture);

// Whether an NV12 buffer holds every byte `region` is read from: `length`
// bytes from the first luma row, rows of `pitch` bytes for both planes, and
// `rows` luma rows before the chroma plane, whose rows each serve two luma
// rows and whose byte pairs each serve two columns.
bool Nv12Holds(int64_t pitch, uint32_t rows, uint64_t length,
               const FrameRegion& region);

// Turns `region` of an NV12 frame into RGBA with rows of `region.width * 4`
// bytes, the only layout Flutter's pixel buffer textures take on Windows.
// Each pixel takes the chroma of its own position in the frame, so a region
// may start and end on any row and column.
void ConvertNv12ToRgba(const uint8_t* y_plane, const uint8_t* uv_plane,
                       size_t pitch, const FrameRegion& region,
                       const YuvMatrix& matrix, uint8_t* rgba);

// What one open camera tells Dart: started once the first frame arrived and
// again when the frames change size, failed once, and after either failing
// or closing, nothing more.
class ScanProgress {
 public:
  struct Started {
    uint32_t width;
    uint32_t height;
  };

  // The event to send for a frame of this size, if any.
  std::optional<Started> FrameArrived(uint32_t width, uint32_t height);

  // Whether to send this failure.
  bool Fail();

  void Close();

 private:
  std::optional<Started> size_;
  bool has_ended_ = false;
};

// The cameras Dart can open, by ids no other listing gives out. Listings run
// on threads of their own and may finish in any order: only the one begun
// last is kept, and none begun before a reset.
class CameraListings {
 public:
  // Starts a listing and returns what to finish it with.
  uint64_t Begin();

  // The ids of `cameras` by their order, when the listing begun as
  // `generation` is the last one, which replaces the cameras of any before.
  // Nothing for one superseded: its cameras cannot be opened.
  std::optional<std::vector<int64_t>> Finish(uint64_t generation,
                                             std::vector<CameraChoice> cameras);

  // The camera of the current listing with `id`, if any.
  const CameraChoice* Find(int64_t id) const;

  // Forgets the cameras and every listing still running.
  void Reset();

 private:
  uint64_t generation_ = 0;
  int64_t next_id_ = 0;
  std::vector<std::pair<int64_t, CameraChoice>> cameras_;
};

}  // namespace meteor_media

#endif  // METEOR_MEDIA_QR_CAMERA_LOGIC_H_
