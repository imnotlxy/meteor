#include "qr_camera_logic.h"

#include <mferror.h>

#include <algorithm>
#include <tuple>
#include <utility>

namespace meteor_media {

const char* WireName(QrCameraProblem problem) {
  switch (problem) {
    case QrCameraProblem::kPermissionDenied:
      return "permissionDenied";
    case QrCameraProblem::kNoCamera:
      return "noCamera";
    case QrCameraProblem::kBusy:
      return "busy";
    case QrCameraProblem::kUnavailable:
      return "unavailable";
    case QrCameraProblem::kFailed:
      return "failed";
  }
  return "failed";
}

QrCameraProblem ProblemOf(HRESULT result) {
  switch (result) {
    case E_ACCESSDENIED:
      return QrCameraProblem::kPermissionDenied;
    case MF_E_PLATFORM_NOT_INITIALIZED:
      return QrCameraProblem::kUnavailable;
    case MF_E_VIDEO_RECORDING_DEVICE_INVALIDATED:
    case MF_E_NO_CAPTURE_DEVICES_AVAILABLE:
    case HRESULT_FROM_WIN32(ERROR_DEVICE_NOT_CONNECTED):
    case HRESULT_FROM_WIN32(ERROR_DEVICE_REMOVED):
    case HRESULT_FROM_WIN32(ERROR_NO_SUCH_DEVICE):
    case HRESULT_FROM_WIN32(ERROR_FILE_NOT_FOUND):
      return QrCameraProblem::kNoCamera;
    case MF_E_VIDEO_RECORDING_DEVICE_PREEMPTED:
    case MF_E_HW_MFT_FAILED_START_STREAMING:
    case MF_E_VIDEO_DEVICE_LOCKED:
    case HRESULT_FROM_WIN32(ERROR_SHARING_VIOLATION):
    case HRESULT_FROM_WIN32(ERROR_BUSY):
    case HRESULT_FROM_WIN32(ERROR_DEVICE_IN_USE):
      return QrCameraProblem::kBusy;
    default:
      return QrCameraProblem::kFailed;
  }
}

CameraPanel PanelOfPhysicalLocation(const std::vector<uint8_t>& location) {
  // Bits 67 to 69 of the buffer, by the ACPI specification of `_PLD`.
  constexpr size_t kPanelByte = 8;
  if (location.size() <= kPanelByte) {
    return CameraPanel::kUnknown;
  }
  switch ((location[kPanelByte] >> 3) & 0x7) {
    case 4:
      return CameraPanel::kFront;
    case 5:
      return CameraPanel::kBack;
    default:
      return CameraPanel::kUnknown;
  }
}

std::vector<CameraChoice> ChooseCameras(const std::vector<FoundCamera>& found) {
  std::vector<CameraChoice> choices;
  for (CameraPanel panel :
       {CameraPanel::kBack, CameraPanel::kFront, CameraPanel::kUnknown}) {
    for (size_t index = 0; index < found.size(); ++index) {
      if (found[index].panel == panel) {
        choices.push_back(
            {index, found[index].symbolic_link, panel == CameraPanel::kFront});
      }
    }
  }
  return choices;
}

bool CameraToOffer(HRESULT enumerated, const std::vector<FoundCamera>& found) {
  return SUCCEEDED(enumerated) && !ChooseCameras(found).empty();
}

std::optional<size_t> ChooseFormat(const std::vector<CaptureFormat>& formats) {
  constexpr uint64_t kMostPixels = 1280 * 720;
  constexpr double kFrameRate = 30;
  auto rank = [&](const CaptureFormat& format) {
    const uint64_t pixels = uint64_t{format.width} * format.height;
    const bool fits = pixels <= kMostPixels;
    const double rate = format.frame_rate;
    // Above 30 costs conversions nobody sees; below it the preview stutters.
    const double rate_rank = rate >= kFrameRate ? -rate : rate - 1000;
    return std::make_tuple(fits, fits ? int64_t(pixels) : -int64_t(pixels),
                           format.nv12, rate_rank);
  };
  std::optional<size_t> best;
  for (size_t index = 0; index < formats.size(); ++index) {
    if (formats[index].width == 0 || formats[index].height == 0) {
      continue;
    }
    if (!best || rank(formats[index]) > rank(formats[*best])) {
      best = index;
    }
  }
  return best;
}

YuvMatrix MatrixFor(bool bt709, bool full_range) {
  if (full_range) {
    return bt709 ? YuvMatrix{256, 0, 403, 48, 120, 475}
                 : YuvMatrix{256, 0, 359, 88, 183, 454};
  }
  return bt709 ? YuvMatrix{298, 16, 459, 55, 136, 541}
               : YuvMatrix{298, 16, 409, 100, 208, 516};
}

namespace {

uint8_t Clamp(int value) {
  return static_cast<uint8_t>(std::clamp(value >> 8, 0, 255));
}

}  // namespace

std::optional<FrameRegion> RegionOf(uint32_t frame_width, uint32_t frame_height,
                                    const std::optional<Aperture>& aperture) {
  if (!aperture) {
    if (frame_width == 0 || frame_height == 0) {
      return std::nullopt;
    }
    return FrameRegion{0, 0, frame_width, frame_height};
  }
  // A pixel the aperture starts within is only partly the picture, so the
  // region starts at the next one; it ends with the last pixel whole inside.
  const int64_t left = int64_t{aperture->x} + (aperture->x_fraction ? 1 : 0);
  const int64_t top = int64_t{aperture->y} + (aperture->y_fraction ? 1 : 0);
  const int64_t right = int64_t{aperture->x} + aperture->width;
  const int64_t bottom = int64_t{aperture->y} + aperture->height;
  if (left < 0 || top < 0 || right <= left || bottom <= top ||
      right > frame_width || bottom > frame_height) {
    return std::nullopt;
  }
  return FrameRegion{uint32_t(left), uint32_t(top), uint32_t(right - left),
                     uint32_t(bottom - top)};
}

bool Nv12Holds(int64_t pitch, uint32_t rows, uint64_t length,
               const FrameRegion& region) {
  if (pitch <= 0 || region.width == 0 || region.height == 0 ||
      uint64_t{region.top} + region.height > rows) {
    return false;
  }
  const uint64_t row_bytes = uint64_t(pitch);
  const uint64_t last_column = uint64_t{region.left} + region.width - 1;
  // The chroma pair of the last column ends one byte after its even start.
  const uint64_t last_chroma_byte = last_column | 1;
  if (last_chroma_byte >= row_bytes) {
    return false;
  }
  const uint64_t last_chroma_row =
      (uint64_t{region.top} + region.height - 1) / 2;
  return row_bytes * rows + last_chroma_row * row_bytes + last_chroma_byte <
         length;
}

void ConvertNv12ToRgba(const uint8_t* y_plane, const uint8_t* uv_plane,
                       size_t pitch, const FrameRegion& region,
                       const YuvMatrix& matrix, uint8_t* rgba) {
  uint8_t* out = rgba;
  for (uint32_t y = region.top; y < region.top + region.height; ++y) {
    const uint8_t* luma = y_plane + y * pitch;
    const uint8_t* chroma = uv_plane + (y / 2) * pitch;
    for (uint32_t x = region.left; x < region.left + region.width; ++x) {
      const int luminance =
          (luma[x] - matrix.luma_offset) * matrix.luma_scale + 128;
      const int u = chroma[x & ~1u] - 128;
      const int v = chroma[x | 1u] - 128;
      out[0] = Clamp(luminance + matrix.red_from_v * v);
      out[1] =
          Clamp(luminance - matrix.green_from_u * u - matrix.green_from_v * v);
      out[2] = Clamp(luminance + matrix.blue_from_u * u);
      out[3] = 255;
      out += 4;
    }
  }
}

std::optional<ScanProgress::Started> ScanProgress::FrameArrived(
    uint32_t width, uint32_t height) {
  if (has_ended_ ||
      (size_ && size_->width == width && size_->height == height)) {
    return std::nullopt;
  }
  size_ = Started{width, height};
  return size_;
}

bool ScanProgress::Fail() {
  if (has_ended_) {
    return false;
  }
  has_ended_ = true;
  return true;
}

void ScanProgress::Close() { has_ended_ = true; }

uint64_t CameraListings::Begin() { return ++generation_; }

std::optional<std::vector<int64_t>> CameraListings::Finish(
    uint64_t generation, std::vector<CameraChoice> cameras) {
  if (generation != generation_) {
    return std::nullopt;
  }
  cameras_.clear();
  std::vector<int64_t> ids;
  for (CameraChoice& camera : cameras) {
    ids.push_back(next_id_);
    cameras_.emplace_back(next_id_++, std::move(camera));
  }
  return ids;
}

const CameraChoice* CameraListings::Find(int64_t id) const {
  for (const auto& [listed_id, camera] : cameras_) {
    if (listed_id == id) {
      return &camera;
    }
  }
  return nullptr;
}

void CameraListings::Reset() {
  ++generation_;
  cameras_.clear();
}

}  // namespace meteor_media
