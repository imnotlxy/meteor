#include "include/meteor_app_lock/meteor_app_lock_plugin_c_api.h"

#include <flutter/plugin_registrar_windows.h>

#include "app_lock_channel.h"

void MeteorAppLockPluginCApiRegisterWithRegistrar(
    FlutterDesktopPluginRegistrarRef registrar) {
  meteor_app_lock::AppLockChannel::RegisterWithRegistrar(
      flutter::PluginRegistrarManager::GetInstance()
          ->GetRegistrar<flutter::PluginRegistrarWindows>(registrar));
}
