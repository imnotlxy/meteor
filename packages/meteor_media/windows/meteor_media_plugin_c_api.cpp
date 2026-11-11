#include "include/meteor_media/meteor_media_plugin_c_api.h"

#include <flutter/plugin_registrar_windows.h>

#include "qr_camera_channel.h"
#include "video_metadata.h"

void MeteorMediaPluginCApiRegisterWithRegistrar(
    FlutterDesktopPluginRegistrarRef registrar) {
  auto* windows_registrar =
      flutter::PluginRegistrarManager::GetInstance()
          ->GetRegistrar<flutter::PluginRegistrarWindows>(registrar);
  meteor_media::VideoMetadataPlugin::RegisterWithRegistrar(windows_registrar);
  meteor_media::QrCameraChannel::RegisterWithRegistrar(windows_registrar);
}
