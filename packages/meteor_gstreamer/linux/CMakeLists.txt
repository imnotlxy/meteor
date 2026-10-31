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

# Flutter reaches this directory through a symlink; the Rust crate and the
# cargokit scripts are found from where it really is.
get_filename_component(PLUGIN_ROOT "${CMAKE_CURRENT_SOURCE_DIR}/.." REALPATH)
get_filename_component(REPOSITORY_ROOT "${PLUGIN_ROOT}/../.." REALPATH)
include("${REPOSITORY_ROOT}/rust_builder/cargokit/cmake/cargokit.cmake")
# Links the GStreamer player into the plugin, which Dart then opens by name.
apply_cargokit(${PLUGIN_NAME} "${PLUGIN_ROOT}/rust" meteor_gstreamer "")
set_target_properties(${PLUGIN_NAME} PROPERTIES
  BUILD_RPATH "$ORIGIN"
  INSTALL_RPATH "$ORIGIN")

set(meteor_gstreamer_bundled_libraries
  "${${PLUGIN_NAME}_cargokit_lib}"
  PARENT_SCOPE
)
