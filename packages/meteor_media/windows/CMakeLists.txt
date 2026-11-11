cmake_minimum_required(VERSION 3.14)

set(PROJECT_NAME "meteor_media")
project(${PROJECT_NAME} LANGUAGES CXX)

cmake_policy(VERSION 3.14...3.25)

# Flutter's generated plugin list links against this exact target name.
set(PLUGIN_NAME "meteor_media_plugin")

add_library(${PLUGIN_NAME} SHARED
  "include/meteor_media/meteor_media_plugin_c_api.h"
  "meteor_media_plugin_c_api.cpp"
  "platform_thread.cpp"
  "platform_thread.h"
  "qr_camera_channel.cpp"
  "qr_camera_channel.h"
  "qr_camera_logic.cpp"
  "qr_camera_logic.h"
  "qr_camera_device.cpp"
  "qr_camera_device.h"
  "qr_capture.cpp"
  "qr_capture.h"
  "qr_frame_buffer.cpp"
  "qr_frame_buffer.h"
  "video_metadata.cpp"
  "video_metadata.h"
)

apply_standard_settings(${PLUGIN_NAME})

# Symbols stay hidden unless exported with FLUTTER_PLUGIN_EXPORT, so they
# cannot clash with other plugins.
set_target_properties(${PLUGIN_NAME} PROPERTIES
  CXX_VISIBILITY_PRESET hidden)
target_compile_definitions(${PLUGIN_NAME} PRIVATE FLUTTER_PLUGIN_IMPL)

target_include_directories(${PLUGIN_NAME} INTERFACE
  "${CMAKE_CURRENT_SOURCE_DIR}/include")
target_link_libraries(${PLUGIN_NAME} PRIVATE flutter flutter_wrapper_plugin)
target_link_libraries(${PLUGIN_NAME} PRIVATE "mf.lib" "mfplat.lib"
  "mfreadwrite.lib" "mfuuid.lib" "windowscodecs.lib" "propsys.lib" "ole32.lib"
  "cfgmgr32.lib" "shell32.lib")

set(meteor_media_bundled_libraries
  ""
  PARENT_SCOPE
)
