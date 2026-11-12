cmake_minimum_required(VERSION 3.14)

set(PROJECT_NAME "meteor_app_lock")
project(${PROJECT_NAME} LANGUAGES CXX)

cmake_policy(VERSION 3.14...3.25)

# Flutter's generated plugin list links against this exact target name.
set(PLUGIN_NAME "meteor_app_lock_plugin")

add_library(${PLUGIN_NAME} SHARED
  "include/meteor_app_lock/meteor_app_lock_plugin_c_api.h"
  "meteor_app_lock_plugin_c_api.cpp"
  "app_lock_channel.cpp"
  "app_lock_channel.h"
  "answer_queue.h"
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
target_link_libraries(${PLUGIN_NAME} PRIVATE "windowsapp.lib")

set(meteor_app_lock_bundled_libraries
  ""
  PARENT_SCOPE
)
