cmake_minimum_required(VERSION 3.14)

set(PROJECT_NAME "meteor_gstreamer")
project(${PROJECT_NAME} LANGUAGES CXX)

cmake_policy(VERSION 3.14...3.25)

# Flutter's generated plugin list links against this exact target name.
set(PLUGIN_NAME "meteor_gstreamer_plugin")

add_library(${PLUGIN_NAME} SHARED
  "include/meteor_gstreamer/meteor_gstreamer_plugin_c_api.h"
  "meteor_gstreamer_plugin_c_api.cpp"
)

apply_standard_settings(${PLUGIN_NAME})

set_target_properties(${PLUGIN_NAME} PROPERTIES
  CXX_VISIBILITY_PRESET hidden)
target_compile_definitions(${PLUGIN_NAME} PRIVATE FLUTTER_PLUGIN_IMPL)

target_include_directories(${PLUGIN_NAME} INTERFACE
  "${CMAKE_CURRENT_SOURCE_DIR}/include")
# The Rust player library and GStreamer are bundled by the package's build
# hook and loaded by name, so there is nothing of them to link here.
target_link_libraries(${PLUGIN_NAME} PRIVATE flutter)

set(meteor_gstreamer_bundled_libraries
  ""
  PARENT_SCOPE
)

# The licences of the GStreamer libraries the build hook bundles go next to
# the executable with them. They are picked by the libraries that are really
# there, so this fails the build when one of them has no licence.
get_directory_property(meteor_gstreamer_flutter_root
  DIRECTORY "${FLUTTER_MANAGED_DIR}" DEFINITION FLUTTER_ROOT)
get_directory_property(meteor_gstreamer_target_platform
  DIRECTORY "${FLUTTER_MANAGED_DIR}" DEFINITION FLUTTER_TARGET_PLATFORM)
string(REPLACE "windows-" "" meteor_gstreamer_architecture
  "${meteor_gstreamer_target_platform}")
install(CODE "
  execute_process(
    COMMAND \"${meteor_gstreamer_flutter_root}/bin/cache/dart-sdk/bin/dart.exe\"
      \"${CMAKE_CURRENT_SOURCE_DIR}/../tool/windows_licenses.dart\"
      \"${meteor_gstreamer_architecture}\"
      \"${PROJECT_BUILD_DIR}native_assets/windows\"
      \"${CMAKE_INSTALL_PREFIX}/licenses/gstreamer\"
    RESULT_VARIABLE meteor_gstreamer_licenses_result)
  if(NOT meteor_gstreamer_licenses_result EQUAL 0)
    message(FATAL_ERROR \"The licences of the bundled GStreamer libraries could not be placed\")
  endif()
  " COMPONENT Runtime)
