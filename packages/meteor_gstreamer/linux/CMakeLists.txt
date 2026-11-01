# The Flutter tooling requires that developers have CMake 3.10 or later
# installed. You should not increase this version, as doing so will cause
# the plugin to fail to compile for some customers of the plugin.
cmake_minimum_required(VERSION 3.10)

set(PROJECT_NAME "meteor_gstreamer")
project(${PROJECT_NAME} LANGUAGES CXX)

set(PLUGIN_NAME "meteor_gstreamer_plugin")

add_library(${PLUGIN_NAME} SHARED
  "meteor_gstreamer_plugin.cc"
)
apply_standard_settings(${PLUGIN_NAME})
set_target_properties(${PLUGIN_NAME} PROPERTIES
  CXX_VISIBILITY_PRESET hidden)
target_compile_definitions(${PLUGIN_NAME} PRIVATE FLUTTER_PLUGIN_IMPL)
target_include_directories(${PLUGIN_NAME} INTERFACE
  "${CMAKE_CURRENT_SOURCE_DIR}/include")
target_link_libraries(${PLUGIN_NAME} PRIVATE flutter)
target_link_libraries(${PLUGIN_NAME} PRIVATE PkgConfig::GTK)

# hook/build.dart builds the Rust player as a native asset while
# flutter_assemble runs, which every target linking `flutter` waits for. It is
# linked by name because no CMake rule produces the file.
target_link_directories(${PLUGIN_NAME} PRIVATE
  "${PROJECT_BUILD_DIR}native_assets/linux")
target_link_libraries(${PLUGIN_NAME} PRIVATE meteor_gstreamer)
set_target_properties(${PLUGIN_NAME} PROPERTIES
  BUILD_RPATH "$ORIGIN"
  INSTALL_RPATH "$ORIGIN")

# The runner bundles native assets itself.
set(meteor_gstreamer_bundled_libraries "" PARENT_SCOPE)
