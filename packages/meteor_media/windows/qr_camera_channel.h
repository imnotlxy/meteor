#ifndef METEOR_MEDIA_QR_CAMERA_CHANNEL_H_
#define METEOR_MEDIA_QR_CAMERA_CHANNEL_H_

#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <flutter/plugin_registrar_windows.h>

#include <memory>
#include <string>

#include "platform_thread.h"
#include "qr_camera_logic.h"
#include "qr_capture.h"

namespace meteor_media {

// `cc.lxy.meteor/qr_camera`: the cameras of the QR scanner, through Media
// Foundation. Dart lists them, opens one with a handle to the hub's decoder
// and the functions to reach it, which the capture owns from then on, and
// hears on the same channel when the preview started or the camera failed.
// Looking for cameras and reading them happen on threads of their own, and
// a camera is only opened when Dart opens it, never to look at it.
class QrCameraChannel : public flutter::Plugin {
 public:
  static void RegisterWithRegistrar(flutter::PluginRegistrarWindows* registrar);

  QrCameraChannel(flutter::BinaryMessenger* messenger,
                  flutter::TextureRegistrar* textures,
                  std::shared_ptr<PlatformThread> platform);
  ~QrCameraChannel() override;

  QrCameraChannel(const QrCameraChannel&) = delete;
  QrCameraChannel& operator=(const QrCameraChannel&) = delete;

 private:
  using Result = flutter::MethodResult<flutter::EncodableValue>;

  void HandleMethodCall(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<Result> result);
  void HasCamera(std::unique_ptr<Result> result);
  void List(std::unique_ptr<Result> result);
  void OpenCamera(int64_t session, int64_t camera, QrFrameDecoder decoder,
                  std::unique_ptr<Result> result);
  void Report(int64_t session, const QrCapture& capture,
              const QrCameraReport& report);
  void Failed(int64_t session, QrCameraProblem problem);

  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
  flutter::TextureRegistrar* textures_;
  std::shared_ptr<PlatformThread> platform_;
  CameraListings listings_;
  QrCaptures captures_;
};

}  // namespace meteor_media

#endif  // METEOR_MEDIA_QR_CAMERA_CHANNEL_H_
