#include "include/meteor_screen_share/meteor_screen_share_plugin_c_api.h"

#include <flutter/plugin_registrar_windows.h>

#include "screen_source_watch.h"

void MeteorScreenSharePluginCApiRegisterWithRegistrar(
    FlutterDesktopPluginRegistrarRef registrar) {
  meteor_screen_share::ScreenSourceWatchPlugin::RegisterWithRegistrar(
      flutter::PluginRegistrarManager::GetInstance()
          ->GetRegistrar<flutter::PluginRegistrarWindows>(registrar));
}
