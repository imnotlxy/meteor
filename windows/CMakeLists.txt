# Project-level configuration.
cmake_minimum_required(VERSION 3.14)
project(meteor LANGUAGES CXX)

# The name of the executable created for the application. Change this to change
# the on-disk name of your application.
set(BINARY_NAME "meteor")

# Explicitly opt in to modern CMake behaviors to avoid warnings with recent
# versions of CMake.
cmake_policy(VERSION 3.14...3.25)

# Define build configuration option.
get_property(IS_MULTICONFIG GLOBAL PROPERTY GENERATOR_IS_MULTI_CONFIG)
if(IS_MULTICONFIG)
  set(CMAKE_CONFIGURATION_TYPES "Debug;Profile;Release"
    CACHE STRING "" FORCE)
else()
  if(NOT CMAKE_BUILD_TYPE AND NOT CMAKE_CONFIGURATION_TYPES)
    set(CMAKE_BUILD_TYPE "Debug" CACHE
      STRING "Flutter build mode" FORCE)
    set_property(CACHE CMAKE_BUILD_TYPE PROPERTY STRINGS
      "Debug" "Profile" "Release")
  endif()
endif()
# Define settings for the Profile build mode.
set(CMAKE_EXE_LINKER_FLAGS_PROFILE "${CMAKE_EXE_LINKER_FLAGS_RELEASE}")
set(CMAKE_SHARED_LINKER_FLAGS_PROFILE "${CMAKE_SHARED_LINKER_FLAGS_RELEASE}")
set(CMAKE_C_FLAGS_PROFILE "${CMAKE_C_FLAGS_RELEASE}")
set(CMAKE_CXX_FLAGS_PROFILE "${CMAKE_CXX_FLAGS_RELEASE}")

# Use Unicode for all projects.
add_definitions(-DUNICODE -D_UNICODE)

# Compilation settings that should be applied to most targets.
#
# Be cautious about adding new options here, as plugins use this function by
# default. In most cases, you should add new options to specific targets instead
# of modifying this function.
function(APPLY_STANDARD_SETTINGS TARGET)
  target_compile_features(${TARGET} PUBLIC cxx_std_17)
  target_compile_options(${TARGET} PRIVATE /W4 /WX /wd"4100")
  # MSVC reads sources in the system code page otherwise, and /WX turns the
  # resulting C4819 warnings in plugin sources into errors on CJK systems.
  target_compile_options(${TARGET} PRIVATE /EHsc /utf-8)
  target_compile_definitions(${TARGET} PRIVATE "_HAS_EXCEPTIONS=0")
  target_compile_definitions(${TARGET} PRIVATE "$<$<CONFIG:Debug>:_DEBUG>")
endfunction()

# Flutter library and tool build rules.
set(FLUTTER_MANAGED_DIR "${CMAKE_CURRENT_SOURCE_DIR}/flutter")
add_subdirectory(${FLUTTER_MANAGED_DIR})

# Application build; see runner/CMakeLists.txt.
add_subdirectory("runner")


# Generated plugin build rules, which manage building the plugins and adding
# them to the application.
include(flutter/generated_plugins.cmake)

# === Patched libwebrtc ===
# flutter_webrtc bundles the libwebrtc.dll its build downloads. The one that
# `just libwebrtc-windows` built takes its place, once verify.cmake found it
# to be built from this checkout for the interface the plugin is compiled
# against and to export all the plugin imports from the download's import
# library, which the plugin stays linked against.
string(REPLACE "windows-" "" PATCHED_LIBWEBRTC_CPU "${FLUTTER_TARGET_PLATFORM}")
set(PATCHED_LIBWEBRTC_RELEASE "win-${PATCHED_LIBWEBRTC_CPU}-release")
set(PATCHED_LIBWEBRTC_ARCHIVE
  "${CMAKE_CURRENT_SOURCE_DIR}/libwebrtc/libwebrtc-${PATCHED_LIBWEBRTC_RELEASE}.zip")
if(EXISTS "${PATCHED_LIBWEBRTC_ARCHIVE}")
  set(LIBWEBRTC_TOOL_DIR "${CMAKE_CURRENT_SOURCE_DIR}/../tool/libwebrtc")
  get_filename_component(FLUTTER_WEBRTC_THIRD_PARTY
    "${CMAKE_CURRENT_SOURCE_DIR}/flutter/ephemeral/.plugin_symlinks/flutter_webrtc/third_party"
    REALPATH)
  get_filename_component(LINKER_DIR "${CMAKE_LINKER}" DIRECTORY)
  find_program(DUMPBIN dumpbin HINTS "${LINKER_DIR}" REQUIRED)
  set(PATCHED_LIBWEBRTC_DIR "${CMAKE_BINARY_DIR}/patched_libwebrtc")
  set(PATCHED_LIBWEBRTC "${PATCHED_LIBWEBRTC_DIR}/libwebrtc.dll")
  file(GLOB LIBWEBRTC_PATCHES CONFIGURE_DEPENDS "${LIBWEBRTC_TOOL_DIR}/patches/*.patch")
  add_custom_command(
    OUTPUT "${PATCHED_LIBWEBRTC}"
    COMMAND ${CMAKE_COMMAND} -E rm -rf "${PATCHED_LIBWEBRTC_RELEASE}" libwebrtc.dll
    COMMAND ${CMAKE_COMMAND} -E tar xf "${PATCHED_LIBWEBRTC_ARCHIVE}"
    COMMAND ${CMAKE_COMMAND}
      "-DUNPACKED=${PATCHED_LIBWEBRTC_DIR}/${PATCHED_LIBWEBRTC_RELEASE}"
      -DTARGET_OS=windows
      "-DTARGET_CPU=${PATCHED_LIBWEBRTC_CPU}"
      "-DPLUGIN_THIRD_PARTY=${FLUTTER_WEBRTC_THIRD_PARTY}"
      "-DDUMPBIN=${DUMPBIN}"
      -P "${LIBWEBRTC_TOOL_DIR}/verify.cmake"
    # Only what passed is there to bundle.
    COMMAND ${CMAKE_COMMAND} -E copy
      "${PATCHED_LIBWEBRTC_RELEASE}/lib/libwebrtc.dll" libwebrtc.dll
    WORKING_DIRECTORY "${PATCHED_LIBWEBRTC_DIR}"
    DEPENDS
      "${PATCHED_LIBWEBRTC_ARCHIVE}"
      "${FLUTTER_WEBRTC_THIRD_PARTY}/libwebrtc_version.ini"
      "${FLUTTER_WEBRTC_THIRD_PARTY}/libwebrtc/lib/libwebrtc.dll.lib"
      "${LIBWEBRTC_TOOL_DIR}/verify.cmake"
      "${LIBWEBRTC_TOOL_DIR}/build.py"
      "${LIBWEBRTC_TOOL_DIR}/fetch.py"
      "${LIBWEBRTC_TOOL_DIR}/windows.py"
      "${LIBWEBRTC_TOOL_DIR}/sources.json"
      "${LIBWEBRTC_TOOL_DIR}/exports.txt"
      ${LIBWEBRTC_PATCHES}
    VERBATIM)
  file(MAKE_DIRECTORY "${PATCHED_LIBWEBRTC_DIR}")
  add_custom_target(patched_libwebrtc DEPENDS "${PATCHED_LIBWEBRTC}")
  add_dependencies(${BINARY_NAME} patched_libwebrtc)
  list(FILTER PLUGIN_BUNDLED_LIBRARIES EXCLUDE REGEX "/libwebrtc\\.dll$")
  list(APPEND PLUGIN_BUNDLED_LIBRARIES "${PATCHED_LIBWEBRTC}")
elseif(DEFINED ENV{METEOR_REQUIRE_PATCHED_LIBWEBRTC})
  message(FATAL_ERROR
    "${PATCHED_LIBWEBRTC_ARCHIVE} is missing. Build it with `just libwebrtc-windows`.")
else()
  message(WARNING
    "Bundling flutter_webrtc's libwebrtc.dll, which can end the app when a "
    "shared window closes, as ${PATCHED_LIBWEBRTC_ARCHIVE} is missing. Build "
    "it with `just libwebrtc-windows`.")
endif()


# === Installation ===
# Support files are copied into place next to the executable, so that it can
# run in place. This is done instead of making a separate bundle (as on Linux)
# so that building and running from within Visual Studio will work.
set(BUILD_BUNDLE_DIR "$<TARGET_FILE_DIR:${BINARY_NAME}>")
# Make the "install" step default, as it's required to run.
set(CMAKE_VS_INCLUDE_INSTALL_TO_DEFAULT_BUILD 1)
if(CMAKE_INSTALL_PREFIX_INITIALIZED_TO_DEFAULT)
  set(CMAKE_INSTALL_PREFIX "${BUILD_BUNDLE_DIR}" CACHE PATH "..." FORCE)
endif()

set(INSTALL_BUNDLE_DATA_DIR "${CMAKE_INSTALL_PREFIX}/data")
set(INSTALL_BUNDLE_LIB_DIR "${CMAKE_INSTALL_PREFIX}")

install(TARGETS ${BINARY_NAME} RUNTIME DESTINATION "${CMAKE_INSTALL_PREFIX}"
  COMPONENT Runtime)

install(FILES "${FLUTTER_ICU_DATA_FILE}" DESTINATION "${INSTALL_BUNDLE_DATA_DIR}"
  COMPONENT Runtime)

install(FILES "${FLUTTER_LIBRARY}" DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
  COMPONENT Runtime)

# Named as the toast icon when registering for notifications.
install(FILES "runner/resources/app_icon.ico"
  DESTINATION "${INSTALL_BUNDLE_DATA_DIR}" COMPONENT Runtime)

if(PLUGIN_BUNDLED_LIBRARIES)
  install(FILES "${PLUGIN_BUNDLED_LIBRARIES}"
    DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
    COMPONENT Runtime)
endif()

# Copy the native assets provided by the build.dart from all packages.
set(NATIVE_ASSETS_DIR "${PROJECT_BUILD_DIR}native_assets/windows/")
install(DIRECTORY "${NATIVE_ASSETS_DIR}"
   DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
   COMPONENT Runtime)

# Fully re-copy the assets directory on each build to avoid having stale files
# from a previous install.
set(FLUTTER_ASSET_DIR_NAME "flutter_assets")
install(CODE "
  file(REMOVE_RECURSE \"${INSTALL_BUNDLE_DATA_DIR}/${FLUTTER_ASSET_DIR_NAME}\")
  " COMPONENT Runtime)
install(DIRECTORY "${PROJECT_BUILD_DIR}/${FLUTTER_ASSET_DIR_NAME}"
  DESTINATION "${INSTALL_BUNDLE_DATA_DIR}" COMPONENT Runtime)

# Install the AOT library on non-Debug builds only.
install(FILES "${AOT_LIBRARY}" DESTINATION "${INSTALL_BUNDLE_DATA_DIR}"
  CONFIGURATIONS Profile;Release
  COMPONENT Runtime)
