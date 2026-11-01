#include "include/meteor_media/meteor_media_plugin_c_api.h"

#include <flutter/plugin_registrar_windows.h>

#include "video_metadata.h"

void MeteorMediaPluginCApiRegisterWithRegistrar(
    FlutterDesktopPluginRegistrarRef registrar) {
  meteor_media::VideoMetadataPlugin::RegisterWithRegistrar(
      flutter::PluginRegistrarManager::GetInstance()
          ->GetRegistrar<flutter::PluginRegistrarWindows>(registrar));
}
