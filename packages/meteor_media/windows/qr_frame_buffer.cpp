#include "qr_frame_buffer.h"

#include <mferror.h>

#include <optional>

using Microsoft::WRL::ComPtr;

namespace meteor_media {

HRESULT ReadLayout(IMFMediaType* type, FrameLayout* layout) {
  UINT32 width = 0;
  UINT32 height = 0;
  if (FAILED(::MFGetAttributeSize(type, MF_MT_FRAME_SIZE, &width, &height))) {
    return MF_E_INVALIDMEDIATYPE;
  }
  LONG stride = 0;
  UINT32 default_stride = 0;
  if (SUCCEEDED(type->GetUINT32(MF_MT_DEFAULT_STRIDE, &default_stride))) {
    stride = static_cast<LONG>(default_stride);
  } else if (FAILED(::MFGetStrideForBitmapInfoHeader(MFVideoFormat_NV12.Data1,
                                                     width, &stride))) {
    return MF_E_INVALIDMEDIATYPE;
  }
  // NV12 has no bottom-up layout.
  if (stride <= 0) {
    return MF_E_INVALIDMEDIATYPE;
  }
  // Decoders that work in blocks of 16 pad the frame and say which part of
  // it is the picture.
  std::optional<Aperture> aperture;
  MFVideoArea area{};
  if (SUCCEEDED(type->GetBlob(MF_MT_MINIMUM_DISPLAY_APERTURE,
                              reinterpret_cast<UINT8*>(&area), sizeof(area),
                              nullptr))) {
    aperture =
        Aperture{area.OffsetX.value, area.OffsetX.fract, area.OffsetY.value,
                 area.OffsetY.fract, area.Area.cx,       area.Area.cy};
  }
  const std::optional<FrameRegion> region = RegionOf(width, height, aperture);
  if (!region) {
    return MF_E_INVALIDMEDIATYPE;
  }
  const UINT32 matrix = ::MFGetAttributeUINT32(type, MF_MT_YUV_MATRIX,
                                               MFVideoTransferMatrix_Unknown);
  const bool bt709 = matrix == MFVideoTransferMatrix_BT709 ||
                     (matrix != MFVideoTransferMatrix_BT601 && height >= 720);
  const bool full_range =
      ::MFGetAttributeUINT32(type, MF_MT_VIDEO_NOMINAL_RANGE,
                             MFNominalRange_Unknown) == MFNominalRange_0_255;
  layout->rows = height;
  layout->stride = stride;
  layout->region = *region;
  layout->matrix = MatrixFor(bt709, full_range);
  return S_OK;
}

LockedNv12::~LockedNv12() {
  if (!locked_) {
    return;
  }
  if (buffer_2d_) {
    buffer_2d_->Unlock2D();
  } else {
    buffer_->Unlock();
  }
}

HRESULT LockedNv12::Lock(IMFSample* sample, const FrameLayout& layout) {
  DWORD buffers = 0;
  HRESULT result = sample->GetBufferCount(&buffers);
  if (FAILED(result)) {
    return result;
  }
  // Only a frame spread over several buffers needs copying into one.
  result = buffers == 1 ? sample->GetBufferByIndex(0, &buffer_)
                        : sample->ConvertToContiguousBuffer(&buffer_);
  if (FAILED(result)) {
    return result;
  }
  BYTE* data = nullptr;
  int64_t pitch = 0;
  uint64_t length = 0;
  if (SUCCEEDED(buffer_.As(&buffer_2d_))) {
    LONG buffer_pitch = 0;
    BYTE* start = nullptr;
    DWORD from_start = 0;
    result = buffer_2d_->Lock2DSize(MF2DBuffer_LockFlags_Read, &data,
                                    &buffer_pitch, &start, &from_start);
    if (FAILED(result)) {
      buffer_2d_.Reset();
      return result;
    }
    locked_ = true;
    pitch = buffer_pitch;
    // A bottom-up buffer starts below its first row: none of NV12 is.
    if (data < start || uint64_t(data - start) > from_start) {
      return MF_E_INVALIDMEDIATYPE;
    }
    length = from_start - uint64_t(data - start);
  } else {
    DWORD current = 0;
    result = buffer_->Lock(&data, nullptr, &current);
    if (FAILED(result)) {
      return result;
    }
    locked_ = true;
    pitch = layout.stride;
    length = current;
  }
  if (!Nv12Holds(pitch, layout.rows, length, layout.region)) {
    return MF_E_BUFFERTOOSMALL;
  }
  frame_.luma = data;
  frame_.chroma = data + size_t(pitch) * layout.rows;
  frame_.pitch = size_t(pitch);
  frame_.region = layout.region;
  frame_.matrix = layout.matrix;
  return S_OK;
}

}  // namespace meteor_media
