//
//  Generated file. Do not edit.
//

// clang-format off

#include "generated_plugin_registrant.h"

#include <connectivity_plus/connectivity_plus_windows_plugin.h>
#include <dynamic_color/dynamic_color_plugin_c_api.h>
#include <file_selector_windows/file_selector_windows.h>
#include <flutter_webrtc/flutter_web_r_t_c_plugin.h>
#include <just_audio_windows/just_audio_windows_plugin.h>
#include <livekit_client/live_kit_plugin.h>
#include <meteor_app_lock/meteor_app_lock_plugin_c_api.h>
#include <meteor_gstreamer/meteor_gstreamer_plugin_c_api.h>
#include <meteor_media/meteor_media_plugin_c_api.h>
#include <meteor_screen_share/meteor_screen_share_plugin_c_api.h>
#include <record_windows/record_windows_plugin_c_api.h>
#include <url_launcher_windows/url_launcher_windows.h>

void RegisterPlugins(flutter::PluginRegistry* registry) {
  ConnectivityPlusWindowsPluginRegisterWithRegistrar(
      registry->GetRegistrarForPlugin("ConnectivityPlusWindowsPlugin"));
  DynamicColorPluginCApiRegisterWithRegistrar(
      registry->GetRegistrarForPlugin("DynamicColorPluginCApi"));
  FileSelectorWindowsRegisterWithRegistrar(
      registry->GetRegistrarForPlugin("FileSelectorWindows"));
  FlutterWebRTCPluginRegisterWithRegistrar(
      registry->GetRegistrarForPlugin("FlutterWebRTCPlugin"));
  JustAudioWindowsPluginRegisterWithRegistrar(
      registry->GetRegistrarForPlugin("JustAudioWindowsPlugin"));
  LiveKitPluginRegisterWithRegistrar(
      registry->GetRegistrarForPlugin("LiveKitPlugin"));
  MeteorAppLockPluginCApiRegisterWithRegistrar(
      registry->GetRegistrarForPlugin("MeteorAppLockPluginCApi"));
  MeteorGstreamerPluginCApiRegisterWithRegistrar(
      registry->GetRegistrarForPlugin("MeteorGstreamerPluginCApi"));
  MeteorMediaPluginCApiRegisterWithRegistrar(
      registry->GetRegistrarForPlugin("MeteorMediaPluginCApi"));
  MeteorScreenSharePluginCApiRegisterWithRegistrar(
      registry->GetRegistrarForPlugin("MeteorScreenSharePluginCApi"));
  RecordWindowsPluginCApiRegisterWithRegistrar(
      registry->GetRegistrarForPlugin("RecordWindowsPluginCApi"));
  UrlLauncherWindowsRegisterWithRegistrar(
      registry->GetRegistrarForPlugin("UrlLauncherWindows"));
}
