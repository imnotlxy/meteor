#include "video_metadata.h"

#include <flutter/standard_method_codec.h>
#include <mfapi.h>
#include <mfidl.h>
#include <mfreadwrite.h>
#include <propvarutil.h>
#include <wincodec.h>
#include <wrl/client.h>

#include <algorithm>
#include <mutex>
#include <optional>
#include <string>
#include <thread>
#include <vector>

using Microsoft::WRL::ComPtr;

namespace meteor_media {

// Shared by the plugin and its read threads. A thread posts its reply while
// holding the lock, and the plugin clears the window under the same lock
// before draining the queue, so no reply can land after the drain.
struct ReplyTarget {
  std::mutex mutex;
  HWND window = nullptr;
};

namespace {

constexpr UINT32 kMaximumThumbnailEdge = 800;
constexpr LONGLONG kStillFrameTime = 10'000'000;  // 1 s in 100 ns units.
constexpr DWORD kVideoStream =
    static_cast<DWORD>(MF_SOURCE_READER_FIRST_VIDEO_STREAM);

struct FinishedRead {
  std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result;
  flutter::EncodableValue metadata;
};

std::wstring Utf16FromUtf8(const std::string& utf8) {
  if (utf8.empty()) {
    return std::wstring();
  }
  int length = ::MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS,
                                     utf8.data(),
                                     static_cast<int>(utf8.size()), nullptr, 0);
  if (length <= 0) {
    return std::wstring();
  }
  std::wstring utf16(length, L'\0');
  ::MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, utf8.data(),
                        static_cast<int>(utf8.size()), utf16.data(), length);
  return utf16;
}

const std::string* StringArgument(const flutter::EncodableMap& arguments,
                                  const char* name) {
  auto entry = arguments.find(flutter::EncodableValue(name));
  if (entry == arguments.end()) {
    return nullptr;
  }
  return std::get_if<std::string>(&entry->second);
}

// The decoded frame, in the stored (unrotated) orientation.
struct Frame {
  UINT32 width = 0;
  UINT32 height = 0;
  std::vector<BYTE> pixels;  // 32 bpp BGRX, top-down.
};

std::optional<Frame> ReadStillFrame(IMFSourceReader* reader,
                                    LONGLONG duration) {
  ComPtr<IMFMediaType> output;
  if (FAILED(::MFCreateMediaType(&output)) ||
      FAILED(output->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video)) ||
      FAILED(output->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_RGB32)) ||
      FAILED(reader->SetCurrentMediaType(kVideoStream, nullptr,
                                         output.Get()))) {
    return std::nullopt;
  }
  if (duration > kStillFrameTime) {
    PROPVARIANT position;
    if (SUCCEEDED(::InitPropVariantFromInt64(kStillFrameTime, &position))) {
      reader->SetCurrentPosition(GUID_NULL, position);
      ::PropVariantClear(&position);
    }
  }

  ComPtr<IMFSample> sample;
  while (!sample) {
    DWORD flags = 0;
    if (FAILED(reader->ReadSample(kVideoStream, 0, nullptr, &flags, nullptr,
                                  &sample)) ||
        (flags & (MF_SOURCE_READERF_ENDOFSTREAM | MF_SOURCE_READERF_ERROR))) {
      return std::nullopt;
    }
  }

  ComPtr<IMFMediaType> decoded;
  Frame frame;
  if (FAILED(reader->GetCurrentMediaType(kVideoStream, &decoded)) ||
      FAILED(::MFGetAttributeSize(decoded.Get(), MF_MT_FRAME_SIZE,
                                  &frame.width, &frame.height)) ||
      frame.width == 0 || frame.height == 0) {
    return std::nullopt;
  }
  LONG stride = static_cast<LONG>(
      ::MFGetAttributeUINT32(decoded.Get(), MF_MT_DEFAULT_STRIDE,
                             frame.width * 4));

  ComPtr<IMFMediaBuffer> buffer;
  if (FAILED(sample->ConvertToContiguousBuffer(&buffer))) {
    return std::nullopt;
  }
  BYTE* data = nullptr;
  DWORD length = 0;
  if (FAILED(buffer->Lock(&data, nullptr, &length))) {
    return std::nullopt;
  }
  const UINT32 row_bytes = frame.width * 4;
  const LONG absolute_stride = stride < 0 ? -stride : stride;
  if (absolute_stride < static_cast<LONG>(row_bytes) ||
      length < static_cast<DWORD>(absolute_stride) * frame.height) {
    buffer->Unlock();
    return std::nullopt;
  }
  frame.pixels.resize(static_cast<size_t>(row_bytes) * frame.height);
  for (UINT32 row = 0; row < frame.height; ++row) {
    // A negative stride means the buffer holds the rows bottom-up.
    const UINT32 source_row = stride < 0 ? frame.height - 1 - row : row;
    std::copy_n(data + static_cast<size_t>(source_row) * absolute_stride,
                row_bytes, frame.pixels.data() + static_cast<size_t>(row) * row_bytes);
  }
  buffer->Unlock();
  return frame;
}

WICBitmapTransformOptions TransformFor(UINT32 rotation) {
  switch (rotation) {
    case 90:
      return WICBitmapTransformRotate90;
    case 180:
      return WICBitmapTransformRotate180;
    case 270:
      return WICBitmapTransformRotate270;
    default:
      return WICBitmapTransformRotate0;
  }
}

// Writes |frame| upright and scaled down as a JPEG; returns its size.
std::optional<std::pair<UINT, UINT>> WriteJpeg(Frame& frame, UINT32 rotation,
                                               const std::wstring& path) {
  ComPtr<IWICImagingFactory> factory;
  if (FAILED(::CoCreateInstance(CLSID_WICImagingFactory, nullptr,
                                CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&factory)))) {
    return std::nullopt;
  }
  ComPtr<IWICBitmap> bitmap;
  if (FAILED(factory->CreateBitmapFromMemory(
          frame.width, frame.height, GUID_WICPixelFormat32bppBGR,
          frame.width * 4, static_cast<UINT>(frame.pixels.size()),
          frame.pixels.data(), &bitmap))) {
    return std::nullopt;
  }

  ComPtr<IWICBitmapSource> source = bitmap;
  const UINT32 longest_edge = (std::max)(frame.width, frame.height);
  if (longest_edge > kMaximumThumbnailEdge) {
    const double scale =
        static_cast<double>(kMaximumThumbnailEdge) / longest_edge;
    ComPtr<IWICBitmapScaler> scaler;
    if (FAILED(factory->CreateBitmapScaler(&scaler)) ||
        FAILED(scaler->Initialize(
            source.Get(),
            (std::max)(1u, static_cast<UINT>(frame.width * scale + 0.5)),
            (std::max)(1u, static_cast<UINT>(frame.height * scale + 0.5)),
            WICBitmapInterpolationModeFant))) {
      return std::nullopt;
    }
    source = scaler;
  }
  if (TransformFor(rotation) != WICBitmapTransformRotate0) {
    ComPtr<IWICBitmapFlipRotator> rotator;
    if (FAILED(factory->CreateBitmapFlipRotator(&rotator)) ||
        FAILED(rotator->Initialize(source.Get(), TransformFor(rotation)))) {
      return std::nullopt;
    }
    source = rotator;
  }

  UINT width = 0;
  UINT height = 0;
  ComPtr<IWICStream> stream;
  ComPtr<IWICBitmapEncoder> encoder;
  ComPtr<IWICBitmapFrameEncode> encoded;
  WICPixelFormatGUID format = GUID_WICPixelFormat24bppBGR;
  if (FAILED(source->GetSize(&width, &height)) ||
      FAILED(factory->CreateStream(&stream)) ||
      FAILED(stream->InitializeFromFilename(path.c_str(), GENERIC_WRITE)) ||
      FAILED(factory->CreateEncoder(GUID_ContainerFormatJpeg, nullptr,
                                    &encoder)) ||
      FAILED(encoder->Initialize(stream.Get(), WICBitmapEncoderNoCache)) ||
      FAILED(encoder->CreateNewFrame(&encoded, nullptr)) ||
      FAILED(encoded->Initialize(nullptr)) ||
      FAILED(encoded->SetSize(width, height)) ||
      FAILED(encoded->SetPixelFormat(&format)) ||
      FAILED(encoded->WriteSource(source.Get(), nullptr)) ||
      FAILED(encoded->Commit()) || FAILED(encoder->Commit())) {
    return std::nullopt;
  }
  return std::make_pair(width, height);
}

flutter::EncodableValue ReadVideo(const std::wstring& path,
                                  const std::wstring& thumbnail_path) {
  ComPtr<IMFAttributes> attributes;
  ComPtr<IMFSourceReader> reader;
  if (FAILED(::MFCreateAttributes(&attributes, 1)) ||
      FAILED(attributes->SetUINT32(MF_SOURCE_READER_ENABLE_VIDEO_PROCESSING,
                                   TRUE)) ||
      FAILED(::MFCreateSourceReaderFromURL(path.c_str(), attributes.Get(),
                                           &reader))) {
    return flutter::EncodableValue();
  }
  reader->SetStreamSelection(
      static_cast<DWORD>(MF_SOURCE_READER_ALL_STREAMS), FALSE);
  reader->SetStreamSelection(kVideoStream, TRUE);

  ComPtr<IMFMediaType> native_type;
  UINT32 stored_width = 0;
  UINT32 stored_height = 0;
  if (FAILED(reader->GetNativeMediaType(kVideoStream, 0, &native_type)) ||
      FAILED(::MFGetAttributeSize(native_type.Get(), MF_MT_FRAME_SIZE,
                                  &stored_width, &stored_height)) ||
      stored_width == 0 || stored_height == 0) {
    return flutter::EncodableValue();
  }
  const UINT32 rotation =
      ::MFGetAttributeUINT32(native_type.Get(), MF_MT_VIDEO_ROTATION, 0);
  const bool quarter_turned = rotation % 180 != 0;

  LONGLONG duration = 0;
  PROPVARIANT duration_value;
  ::PropVariantInit(&duration_value);
  if (SUCCEEDED(reader->GetPresentationAttribute(
          static_cast<DWORD>(MF_SOURCE_READER_MEDIASOURCE), MF_PD_DURATION,
          &duration_value)) &&
      duration_value.vt == VT_UI8) {
    duration = static_cast<LONGLONG>(duration_value.uhVal.QuadPart);
  }
  ::PropVariantClear(&duration_value);

  flutter::EncodableMap metadata{
      {flutter::EncodableValue("width"),
       flutter::EncodableValue(static_cast<int32_t>(
           quarter_turned ? stored_height : stored_width))},
      {flutter::EncodableValue("height"),
       flutter::EncodableValue(static_cast<int32_t>(
           quarter_turned ? stored_width : stored_height))},
      {flutter::EncodableValue("durationMs"),
       flutter::EncodableValue(static_cast<int64_t>(duration / 10'000))},
  };

  std::optional<Frame> frame = ReadStillFrame(reader.Get(), duration);
  if (frame) {
    auto size = WriteJpeg(*frame, rotation, thumbnail_path);
    if (size) {
      metadata[flutter::EncodableValue("thumbnailWidth")] =
          flutter::EncodableValue(static_cast<int32_t>(size->first));
      metadata[flutter::EncodableValue("thumbnailHeight")] =
          flutter::EncodableValue(static_cast<int32_t>(size->second));
    }
  }
  return flutter::EncodableValue(metadata);
}

constexpr UINT kReadFinishedMessage = WM_APP + 0x4d;
constexpr wchar_t kReplyWindowClass[] = L"MeteorMediaVideoMetadataReplies";

void ReadOnWorker(std::wstring path, std::wstring thumbnail_path,
                  std::unique_ptr<FinishedRead> read,
                  std::shared_ptr<ReplyTarget> target) {
  const bool com_ready =
      SUCCEEDED(::CoInitializeEx(nullptr, COINIT_MULTITHREADED));
  if (com_ready && SUCCEEDED(::MFStartup(MF_VERSION, MFSTARTUP_LITE))) {
    read->metadata = ReadVideo(path, thumbnail_path);
    ::MFShutdown();
  }
  if (com_ready) {
    ::CoUninitialize();
  }
  std::lock_guard<std::mutex> lock(target->mutex);
  // A missing window means the engine the reply was for is gone.
  if (target->window &&
      ::PostMessage(target->window, kReadFinishedMessage, 0,
                    reinterpret_cast<LPARAM>(read.get()))) {
    read.release();
  }
}

HWND CreateReplyWindow(WNDPROC window_proc) {
  HINSTANCE instance = ::GetModuleHandle(nullptr);
  WNDCLASSEXW window_class{};
  window_class.cbSize = sizeof(window_class);
  window_class.lpfnWndProc = window_proc;
  window_class.hInstance = instance;
  window_class.lpszClassName = kReplyWindowClass;
  // A second engine registers the class again, which fails harmlessly.
  ::RegisterClassExW(&window_class);
  return ::CreateWindowExW(0, kReplyWindowClass, L"", 0, 0, 0, 0, 0,
                           HWND_MESSAGE, nullptr, instance, nullptr);
}

}  // namespace

// static
void VideoMetadataPlugin::RegisterWithRegistrar(
    flutter::PluginRegistrarWindows* registrar) {
  registrar->AddPlugin(
      std::make_unique<VideoMetadataPlugin>(registrar->messenger()));
}

VideoMetadataPlugin::VideoMetadataPlugin(flutter::BinaryMessenger* messenger)
    : channel_(std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          messenger, "cc.lxy.meteor/video_metadata",
          &flutter::StandardMethodCodec::GetInstance())),
      reply_window_(CreateReplyWindow(&VideoMetadataPlugin::ReplyWindowProc)),
      reply_target_(std::make_shared<ReplyTarget>()) {
  // Without a window to reply through no handler is set, so Dart finds no
  // reader on this platform and sends the video without metadata.
  if (!reply_window_) {
    return;
  }
  reply_target_->window = reply_window_;
  channel_->SetMethodCallHandler(
      [target = reply_target_](
          const flutter::MethodCall<flutter::EncodableValue>& call,
          std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
              result) {
        if (call.method_name() != "readVideo") {
          result->NotImplemented();
          return;
        }
        const auto* arguments =
            std::get_if<flutter::EncodableMap>(call.arguments());
        const std::string* path =
            arguments ? StringArgument(*arguments, "path") : nullptr;
        const std::string* thumbnail_path =
            arguments ? StringArgument(*arguments, "thumbnailPath") : nullptr;
        if (!path || !thumbnail_path) {
          result->Error("invalid_video",
                        "Expected a video path and a thumbnail path");
          return;
        }
        auto read = std::make_unique<FinishedRead>();
        read->result = std::move(result);
        std::thread(ReadOnWorker, Utf16FromUtf8(*path),
                    Utf16FromUtf8(*thumbnail_path), std::move(read), target)
            .detach();
      });
}

VideoMetadataPlugin::~VideoMetadataPlugin() {
  if (!reply_window_) {
    return;
  }
  {
    std::lock_guard<std::mutex> lock(reply_target_->mutex);
    reply_target_->window = nullptr;
  }
  // The engine these replies were for is going away with this plugin.
  MSG message;
  while (::PeekMessage(&message, reply_window_, kReadFinishedMessage,
                       kReadFinishedMessage, PM_REMOVE)) {
    delete reinterpret_cast<FinishedRead*>(message.lParam);
  }
  ::DestroyWindow(reply_window_);
}

// static
LRESULT CALLBACK VideoMetadataPlugin::ReplyWindowProc(HWND window,
                                                      UINT message,
                                                      WPARAM wparam,
                                                      LPARAM lparam) {
  if (message != kReadFinishedMessage) {
    return ::DefWindowProc(window, message, wparam, lparam);
  }
  std::unique_ptr<FinishedRead> read(reinterpret_cast<FinishedRead*>(lparam));
  read->result->Success(read->metadata);
  return 0;
}

}  // namespace meteor_media
