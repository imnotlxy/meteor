#include "qr_camera_device.h"

#include <mfapi.h>
#include <mferror.h>
#include <mfidl.h>
#include <mfreadwrite.h>
#include <wrl/client.h>

#include <atomic>
#include <mutex>
#include <optional>
#include <utility>
#include <vector>

#include "qr_frame_buffer.h"

using Microsoft::WRL::ComPtr;

namespace meteor_media {

namespace {

constexpr DWORD kVideoStream =
    static_cast<DWORD>(MF_SOURCE_READER_FIRST_VIDEO_STREAM);

// Picks the camera's format and asks the reader for NV12 in it, which the
// reader converts to when the camera has no NV12 of its own.
HRESULT ChooseOutput(IMFSourceReader* reader) {
  std::vector<ComPtr<IMFMediaType>> types;
  std::vector<CaptureFormat> formats;
  for (DWORD index = 0;; ++index) {
    ComPtr<IMFMediaType> type;
    if (FAILED(reader->GetNativeMediaType(kVideoStream, index, &type))) {
      break;
    }
    GUID subtype{};
    type->GetGUID(MF_MT_SUBTYPE, &subtype);
    CaptureFormat format;
    format.nv12 = subtype == MFVideoFormat_NV12;
    ::MFGetAttributeSize(type.Get(), MF_MT_FRAME_SIZE, &format.width,
                         &format.height);
    UINT32 numerator = 0;
    UINT32 denominator = 0;
    if (SUCCEEDED(::MFGetAttributeRatio(type.Get(), MF_MT_FRAME_RATE,
                                        &numerator, &denominator)) &&
        denominator != 0) {
      format.frame_rate = double(numerator) / denominator;
    }
    types.push_back(type);
    formats.push_back(format);
  }
  const std::optional<size_t> chosen = ChooseFormat(formats);
  if (!chosen) {
    return MF_E_INVALIDMEDIATYPE;
  }
  IMFMediaType* native = types[*chosen].Get();
  ComPtr<IMFSourceReaderEx> reader_ex;
  DWORD flags = 0;
  HRESULT result = reader->QueryInterface(IID_PPV_ARGS(&reader_ex));
  if (SUCCEEDED(result)) {
    result = reader_ex->SetNativeMediaType(kVideoStream, native, &flags);
  }
  if (FAILED(result) || formats[*chosen].nv12) {
    return FAILED(result)
               ? result
               : reader->SetCurrentMediaType(kVideoStream, nullptr, native);
  }
  ComPtr<IMFMediaType> output;
  result = ::MFCreateMediaType(&output);
  if (FAILED(result)) {
    return result;
  }
  output->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video);
  output->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_NV12);
  ::MFSetAttributeSize(output.Get(), MF_MT_FRAME_SIZE, formats[*chosen].width,
                       formats[*chosen].height);
  UINT64 frame_rate = 0;
  if (SUCCEEDED(native->GetUINT64(MF_MT_FRAME_RATE, &frame_rate))) {
    output->SetUINT64(MF_MT_FRAME_RATE, frame_rate);
  }
  return reader->SetCurrentMediaType(kVideoStream, nullptr, output.Get());
}

HRESULT LayoutOf(IMFSourceReader* reader, FrameLayout* layout) {
  ComPtr<IMFMediaType> type;
  const HRESULT result = reader->GetCurrentMediaType(kVideoStream, &type);
  return FAILED(result) ? result : ReadLayout(type.Get(), layout);
}

// Hands the reader's completions to the capture, which holds the reader's
// device: the reader holds this, so this only borrows the reader, and only
// until the device lets go of it.
class ReaderCallback : public IMFSourceReaderCallback {
 public:
  explicit ReaderCallback(std::shared_ptr<CaptureReads> reads)
      : reads_(std::move(reads)) {}

  void Attach(IMFSourceReader* reader, const FrameLayout& layout) {
    std::lock_guard<std::mutex> lock(mutex_);
    reader_ = reader;
    layout_ = layout;
  }

  void Detach() {
    std::lock_guard<std::mutex> lock(mutex_);
    reader_ = nullptr;
  }

  STDMETHODIMP QueryInterface(REFIID id, void** object) override {
    if (!object) {
      return E_POINTER;
    }
    if (id == __uuidof(IUnknown) || id == __uuidof(IMFSourceReaderCallback)) {
      *object = static_cast<IMFSourceReaderCallback*>(this);
      AddRef();
      return S_OK;
    }
    *object = nullptr;
    return E_NOINTERFACE;
  }

  STDMETHODIMP_(ULONG) AddRef() override { return ++references_; }

  STDMETHODIMP_(ULONG) Release() override {
    const ULONG left = --references_;
    if (left == 0) {
      delete this;
    }
    return left;
  }

  STDMETHODIMP OnReadSample(HRESULT status, DWORD, DWORD flags, LONGLONG,
                            IMFSample* sample) override {
    std::lock_guard<std::mutex> lock(mutex_);
    if (SUCCEEDED(status) && (flags & MF_SOURCE_READERF_ERROR)) {
      status = E_FAIL;
    }
    // A camera's stream only ends when the camera goes away.
    if (SUCCEEDED(status) && (flags & MF_SOURCE_READERF_ENDOFSTREAM)) {
      status = HRESULT_FROM_WIN32(ERROR_DEVICE_NOT_CONNECTED);
    }
    if (SUCCEEDED(status) &&
        (flags & MF_SOURCE_READERF_CURRENTMEDIATYPECHANGED)) {
      status = reader_ ? LayoutOf(reader_, &layout_) : MF_E_SHUTDOWN;
    }
    if (FAILED(status) || !sample) {
      reads_->OnRead(status, nullptr);
      return S_OK;
    }
    LockedNv12 locked;
    status = locked.Lock(sample, layout_);
    reads_->OnRead(status, SUCCEEDED(status) ? &locked.frame() : nullptr);
    return S_OK;
  }

  STDMETHODIMP OnFlush(DWORD) override {
    reads_->Flushed();
    return S_OK;
  }

  STDMETHODIMP OnEvent(DWORD, IMFMediaEvent*) override { return S_OK; }

 private:
  virtual ~ReaderCallback() = default;

  std::atomic<ULONG> references_{1};
  const std::shared_ptr<CaptureReads> reads_;
  std::mutex mutex_;
  IMFSourceReader* reader_ = nullptr;
  FrameLayout layout_;
};

// Media Foundation is started on the capture's thread and shut down there
// after the camera, which it outlives.
class MediaFoundationCamera : public CaptureDevice {
 public:
  explicit MediaFoundationCamera(std::wstring symbolic_link)
      : symbolic_link_(std::move(symbolic_link)),
        com_ready_(SUCCEEDED(::CoInitializeEx(nullptr, COINIT_MULTITHREADED))),
        media_foundation_ready_(com_ready_ &&
                                SUCCEEDED(::MFStartup(MF_VERSION))) {}

  ~MediaFoundationCamera() override {
    if (callback_) {
      callback_->Detach();
    }
    reader_.Reset();
    if (source_) {
      source_->Shutdown();
    }
    source_.Reset();
    callback_.Reset();
    if (media_foundation_ready_) {
      ::MFShutdown();
    }
    if (com_ready_) {
      ::CoUninitialize();
    }
  }

  HRESULT Start(std::shared_ptr<CaptureReads> reads) override {
    if (!media_foundation_ready_) {
      return MF_E_PLATFORM_NOT_INITIALIZED;
    }
    ComPtr<IMFAttributes> device;
    HRESULT result = ::MFCreateAttributes(&device, 2);
    if (FAILED(result)) {
      return result;
    }
    device->SetGUID(MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE,
                    MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE_VIDCAP_GUID);
    device->SetString(MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE_VIDCAP_SYMBOLIC_LINK,
                      symbolic_link_.c_str());
    result = ::MFCreateDeviceSource(device.Get(), &source_);
    if (FAILED(result)) {
      return result;
    }
    callback_.Attach(new ReaderCallback(std::move(reads)));
    ComPtr<IMFAttributes> options;
    result = ::MFCreateAttributes(&options, 2);
    if (SUCCEEDED(result)) {
      options->SetUINT32(MF_SOURCE_READER_ENABLE_ADVANCED_VIDEO_PROCESSING,
                         TRUE);
      result =
          options->SetUnknown(MF_SOURCE_READER_ASYNC_CALLBACK, callback_.Get());
    }
    if (SUCCEEDED(result)) {
      result = ::MFCreateSourceReaderFromMediaSource(source_.Get(),
                                                     options.Get(), &reader_);
    }
    if (SUCCEEDED(result)) {
      reader_->SetStreamSelection(
          static_cast<DWORD>(MF_SOURCE_READER_ALL_STREAMS), FALSE);
      result = reader_->SetStreamSelection(kVideoStream, TRUE);
    }
    if (SUCCEEDED(result)) {
      result = ChooseOutput(reader_.Get());
    }
    FrameLayout layout;
    if (SUCCEEDED(result)) {
      result = LayoutOf(reader_.Get(), &layout);
    }
    if (SUCCEEDED(result)) {
      callback_->Attach(reader_.Get(), layout);
    }
    return result;
  }

  HRESULT RequestRead() override {
    return reader_->ReadSample(kVideoStream, 0, nullptr, nullptr, nullptr,
                               nullptr);
  }

  HRESULT Flush() override { return reader_->Flush(kVideoStream); }

 private:
  const std::wstring symbolic_link_;
  const bool com_ready_;
  const bool media_foundation_ready_;
  ComPtr<IMFMediaSource> source_;
  ComPtr<ReaderCallback> callback_;
  ComPtr<IMFSourceReader> reader_;
};

}  // namespace

std::unique_ptr<CaptureDevice> CameraDevice(std::wstring symbolic_link) {
  return std::make_unique<MediaFoundationCamera>(std::move(symbolic_link));
}

}  // namespace meteor_media
