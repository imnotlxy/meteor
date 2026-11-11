#include "qr_camera_channel.h"

// clang-format off
#include <initguid.h>
#include <devpkey.h>
// clang-format on
#include <cfgmgr32.h>
#include <flutter/standard_method_codec.h>
#include <mfapi.h>
#include <mferror.h>
#include <mfidl.h>
#include <shellapi.h>
#include <wrl/client.h>

#include <optional>
#include <thread>
#include <utility>
#include <vector>

#include "qr_camera_device.h"

using Microsoft::WRL::ComPtr;

namespace meteor_media {

namespace {

using flutter::EncodableList;
using flutter::EncodableMap;
using flutter::EncodableValue;

struct Listing {
  std::vector<CameraChoice> cameras;
  std::optional<QrCameraProblem> problem;
};

// The texture a capture shows its preview in. It stays until the engine
// let go of the texture, as it holds what the engine copies from.
class FlutterPreview : public PreviewTarget,
                       public std::enable_shared_from_this<FlutterPreview> {
 public:
  FlutterPreview(flutter::TextureRegistrar* registrar,
                 std::shared_ptr<Preview> preview)
      : registrar_(registrar),
        preview_(std::move(preview)),
        texture_(flutter::PixelBufferTexture(
            [this](size_t, size_t) { return Lend(); })) {
    texture_id_ = registrar_->RegisterTexture(&texture_);
  }

  int64_t texture_id() const { return texture_id_; }

  void FrameAvailable() override {
    registrar_->MarkTextureFrameAvailable(texture_id_);
  }

  void Unregister(std::function<void()> done) override {
    registrar_->UnregisterTexture(
        texture_id_,
        [kept = shared_from_this(), done = std::move(done)] { done(); });
  }

 private:
  // The preview stays locked from here until the engine is done copying,
  // so that a frame is never swapped out while it is read.
  const FlutterDesktopPixelBuffer* Lend() {
    preview_->mutex.lock();
    if (preview_->frame.empty()) {
      preview_->mutex.unlock();
      return nullptr;
    }
    buffer_.buffer = preview_->frame.data();
    buffer_.width = preview_->width;
    buffer_.height = preview_->height;
    buffer_.release_context = preview_.get();
    buffer_.release_callback = [](void* context) {
      static_cast<Preview*>(context)->mutex.unlock();
    };
    return &buffer_;
  }

  flutter::TextureRegistrar* const registrar_;
  const std::shared_ptr<Preview> preview_;
  flutter::TextureVariant texture_;
  FlutterDesktopPixelBuffer buffer_{};
  int64_t texture_id_ = -1;
};

std::string Utf8FromUtf16(const std::wstring& utf16) {
  if (utf16.empty()) {
    return std::string();
  }
  const int length = ::WideCharToMultiByte(CP_UTF8, 0, utf16.data(),
                                           static_cast<int>(utf16.size()),
                                           nullptr, 0, nullptr, nullptr);
  if (length <= 0) {
    return std::string();
  }
  std::string utf8(length, '\0');
  ::WideCharToMultiByte(CP_UTF8, 0, utf16.data(),
                        static_cast<int>(utf16.size()), utf8.data(), length,
                        nullptr, nullptr);
  return utf8;
}

CameraPanel PanelOf(const std::wstring& symbolic_link) {
  DEVPROPTYPE type = 0;
  wchar_t instance[MAX_DEVICE_ID_LEN + 1] = {};
  ULONG size = sizeof(instance);
  if (::CM_Get_Device_Interface_PropertyW(
          symbolic_link.c_str(), &DEVPKEY_Device_InstanceId, &type,
          reinterpret_cast<PBYTE>(instance), &size, 0) != CR_SUCCESS ||
      type != DEVPROP_TYPE_STRING) {
    return CameraPanel::kUnknown;
  }
  DEVINST device = 0;
  if (::CM_Locate_DevNodeW(&device, instance, CM_LOCATE_DEVNODE_NORMAL) !=
      CR_SUCCESS) {
    return CameraPanel::kUnknown;
  }
  std::vector<uint8_t> location(64);
  size = static_cast<ULONG>(location.size());
  if (::CM_Get_DevNode_PropertyW(device, &DEVPKEY_Device_PhysicalDeviceLocation,
                                 &type, location.data(), &size,
                                 0) != CR_SUCCESS ||
      type != DEVPROP_TYPE_BINARY) {
    return CameraPanel::kUnknown;
  }
  location.resize(size);
  return PanelOfPhysicalLocation(location);
}

// What Media Foundation lists as cameras. Windows lists them whatever the
// privacy settings say and refuses only to open them, which is when the
// user is asked to change them.
HRESULT EnumerateCameras(bool locate, std::vector<FoundCamera>* found) {
  ComPtr<IMFAttributes> filter;
  HRESULT result = ::MFCreateAttributes(&filter, 1);
  if (SUCCEEDED(result)) {
    result = filter->SetGUID(MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE,
                             MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE_VIDCAP_GUID);
  }
  IMFActivate** devices = nullptr;
  UINT32 count = 0;
  if (SUCCEEDED(result)) {
    result = ::MFEnumDeviceSources(filter.Get(), &devices, &count);
  }
  if (FAILED(result)) {
    return result;
  }
  for (UINT32 index = 0; index < count; ++index) {
    wchar_t* link = nullptr;
    UINT32 length = 0;
    if (SUCCEEDED(devices[index]->GetAllocatedString(
            MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE_VIDCAP_SYMBOLIC_LINK, &link,
            &length))) {
      found->push_back({link, locate ? PanelOf(link) : CameraPanel::kUnknown});
      ::CoTaskMemFree(link);
    }
    devices[index]->Release();
  }
  ::CoTaskMemFree(devices);
  return S_OK;
}

// Enumerates the cameras on this thread, with Media Foundation started for
// it, and fails with MF_E_PLATFORM_NOT_INITIALIZED without it.
HRESULT EnumerateCamerasOnThisThread(bool locate,
                                     std::vector<FoundCamera>* found) {
  const bool com_ready =
      SUCCEEDED(::CoInitializeEx(nullptr, COINIT_MULTITHREADED));
  HRESULT result = MF_E_PLATFORM_NOT_INITIALIZED;
  if (com_ready && SUCCEEDED(::MFStartup(MF_VERSION))) {
    result = EnumerateCameras(locate, found);
    ::MFShutdown();
  }
  if (com_ready) {
    ::CoUninitialize();
  }
  return result;
}

Listing FindCamerasOnThisThread() {
  Listing listing;
  std::vector<FoundCamera> found;
  const HRESULT result = EnumerateCamerasOnThisThread(true, &found);
  if (FAILED(result)) {
    listing.problem = ProblemOf(result);
  } else {
    listing.cameras = ChooseCameras(found);
  }
  return listing;
}

const EncodableValue* Argument(const EncodableMap& arguments,
                               const char* name) {
  auto entry = arguments.find(EncodableValue(name));
  return entry == arguments.end() ? nullptr : &entry->second;
}

std::optional<int64_t> IntegerOf(const EncodableValue* value) {
  if (!value) {
    return std::nullopt;
  }
  if (const auto* narrow = std::get_if<int32_t>(value)) {
    return *narrow;
  }
  if (const auto* wide = std::get_if<int64_t>(value)) {
    return *wide;
  }
  return std::nullopt;
}

}  // namespace

// static
void QrCameraChannel::RegisterWithRegistrar(
    flutter::PluginRegistrarWindows* registrar) {
  std::shared_ptr<PlatformThread> platform = PlatformThread::Create();
  // Without a way back to the platform thread no handler is set, and Dart
  // finds no cameras on this platform.
  if (!platform) {
    return;
  }
  registrar->AddPlugin(std::make_unique<QrCameraChannel>(
      registrar->messenger(), registrar->texture_registrar(),
      std::move(platform)));
}

QrCameraChannel::QrCameraChannel(flutter::BinaryMessenger* messenger,
                                 flutter::TextureRegistrar* textures,
                                 std::shared_ptr<PlatformThread> platform)
    : channel_(std::make_unique<flutter::MethodChannel<EncodableValue>>(
          messenger, "cc.lxy.meteor/qr_camera",
          &flutter::StandardMethodCodec::GetInstance())),
      textures_(textures),
      platform_(std::move(platform)) {
  channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<EncodableValue>& call,
             std::unique_ptr<Result> result) {
        HandleMethodCall(call, std::move(result));
      });
}

// The method handler is left as it is: the engine lets go of the messenger
// before it destroys its plugins, and clearing it then crashes.
QrCameraChannel::~QrCameraChannel() {
  // Listings and captures still running post nothing that runs from now on,
  // and closed captures reach neither the textures nor the channel.
  platform_->Stop();
  captures_.CloseAll();
}

void QrCameraChannel::HandleMethodCall(
    const flutter::MethodCall<EncodableValue>& call,
    std::unique_ptr<Result> result) {
  const std::string& method = call.method_name();
  // A restarted Dart isolate knows nothing of the cameras its predecessor
  // left open.
  if (method == "reset") {
    captures_.CloseAll();
    listings_.Reset();
    result->Success();
  } else if (method == "hasCamera") {
    HasCamera(std::move(result));
  } else if (method == "list") {
    List(std::move(result));
  } else if (method == "open") {
    const auto* arguments = std::get_if<EncodableMap>(call.arguments());
    std::optional<int64_t> session, camera, decoder, offer, release;
    if (arguments) {
      session = IntegerOf(Argument(*arguments, "session"));
      camera = IntegerOf(Argument(*arguments, "camera"));
      decoder = IntegerOf(Argument(*arguments, "decoder"));
      offer = IntegerOf(Argument(*arguments, "offer"));
      release = IntegerOf(Argument(*arguments, "release"));
    }
    if (!session || !camera || !decoder || !offer || !release || !*offer ||
        !*release) {
      result->Error("invalid_arguments");
      return;
    }
    OpenCamera(*session, *camera,
               QrFrameDecoder{
                   reinterpret_cast<const void*>(*decoder),
                   reinterpret_cast<QrFrameDecoder::Offer>(*offer),
                   reinterpret_cast<QrFrameDecoder::Release>(*release),
               },
               std::move(result));
  } else if (method == "close") {
    if (std::optional<int64_t> session = IntegerOf(call.arguments())) {
      captures_.Close(*session);
    }
    result->Success();
  } else if (method == "openSettings") {
    ::ShellExecuteW(nullptr, L"open", L"ms-settings:privacy-webcam", nullptr,
                    nullptr, SW_SHOWNORMAL);
    result->Success();
  } else {
    result->NotImplemented();
  }
}

void QrCameraChannel::HasCamera(std::unique_ptr<Result> result) {
  std::shared_ptr<Result> reply(std::move(result));
  std::thread([reply, platform = platform_] {
    // Which side a camera faces does not matter to whether there is one.
    std::vector<FoundCamera> found;
    const HRESULT enumerated = EnumerateCamerasOnThisThread(false, &found);
    const bool present = CameraToOffer(enumerated, found);
    platform->Post(
        [reply, present] { reply->Success(EncodableValue(present)); });
  }).detach();
}

void QrCameraChannel::List(std::unique_ptr<Result> result) {
  std::shared_ptr<Result> reply(std::move(result));
  const uint64_t generation = listings_.Begin();
  std::thread([this, reply, generation, platform = platform_] {
    Listing listing = FindCamerasOnThisThread();
    platform->Post([this, reply, generation, listing = std::move(listing)] {
      std::vector<std::wstring> names;
      for (const CameraChoice& camera : listing.cameras) {
        names.push_back(camera.name);
      }
      // A listing another one or a reset superseded offers nothing, as
      // Dart no longer opens cameras of it.
      const std::vector<int64_t> ids =
          listings_.Finish(generation, listing.cameras)
              .value_or(std::vector<int64_t>());
      EncodableList cameras;
      for (size_t index = 0; index < ids.size(); ++index) {
        cameras.push_back(EncodableMap{
            {EncodableValue("id"), EncodableValue(ids[index])},
            {EncodableValue("name"),
             EncodableValue(Utf8FromUtf16(names[index]))},
        });
      }
      EncodableMap reply_map{{EncodableValue("cameras"), cameras}};
      if (listing.problem) {
        reply_map[EncodableValue("problem")] =
            EncodableValue(WireName(*listing.problem));
      }
      reply->Success(EncodableValue(reply_map));
    });
  }).detach();
}

void QrCameraChannel::OpenCamera(int64_t session, int64_t camera,
                                 QrFrameDecoder decoder,
                                 std::unique_ptr<Result> result) {
  captures_.Close(session);
  const CameraChoice* choice = listings_.Find(camera);
  if (!choice) {
    decoder.release(decoder.handle);
    result->Success();
    Failed(session, QrCameraProblem::kNoCamera);
    return;
  }
  int64_t texture_id = -1;
  captures_.Open(
      session, choice->name, choice->mirrored,
      [&](std::shared_ptr<StopSignal> previous) {
        auto preview = std::make_shared<Preview>();
        auto target = std::make_shared<FlutterPreview>(textures_, preview);
        texture_id = target->texture_id();
        return QrCapture::Start(
            [link = choice->name] { return CameraDevice(link); }, decoder,
            std::move(preview), std::move(target), std::move(previous),
            [this, session, platform = platform_](
                std::shared_ptr<QrCapture> capture,
                const QrCameraReport& report) {
              platform->Post([this, session, capture, report] {
                Report(session, *capture, report);
              });
            });
      });
  result->Success(EncodableValue(texture_id));
}

void QrCameraChannel::Report(int64_t session, const QrCapture& capture,
                             const QrCameraReport& report) {
  QrCaptures::Session* open = captures_.Find(session);
  if (!open || open->capture.get() != &capture) {
    return;
  }
  if (report.failed) {
    if (open->progress.Fail()) {
      Failed(session, report.problem);
    }
    return;
  }
  if (auto started = open->progress.FrameArrived(report.width, report.height)) {
    channel_->InvokeMethod(
        "started",
        std::make_unique<EncodableValue>(EncodableMap{
            {EncodableValue("session"), EncodableValue(session)},
            {EncodableValue("width"),
             EncodableValue(static_cast<int64_t>(started->width))},
            {EncodableValue("height"),
             EncodableValue(static_cast<int64_t>(started->height))},
            {EncodableValue("quarterTurns"), EncodableValue(0)},
            {EncodableValue("mirrored"), EncodableValue(open->mirrored)},
        }));
  }
}

// Windows only tells that its privacy settings keep the camera from this
// app when the camera is opened, so that is when the user is asked to
// change them.
void QrCameraChannel::Failed(int64_t session, QrCameraProblem problem) {
  channel_->InvokeMethod(
      "failed",
      std::make_unique<EncodableValue>(EncodableMap{
          {EncodableValue("session"), EncodableValue(session)},
          {EncodableValue("problem"), EncodableValue(WireName(problem))},
          {EncodableValue("askInSettings"),
           EncodableValue(problem == QrCameraProblem::kPermissionDenied)},
      }));
}

}  // namespace meteor_media
