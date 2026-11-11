# Project-level configuration.
cmake_minimum_required(VERSION 3.13)
project(runner LANGUAGES CXX)

# The name of the executable created for the application. Change this to change
# the on-disk name of your application.
set(BINARY_NAME "meteor")
# The unique GTK application identifier for this application. See:
# https://wiki.gnome.org/HowDoI/ChooseApplicationID
set(APPLICATION_ID "cc.lxy.meteor")

# Explicitly opt in to modern CMake behaviors to avoid warnings with recent
# versions of CMake.
cmake_policy(SET CMP0063 NEW)

# Load bundled libraries from the lib/ directory relative to the binary.
set(CMAKE_INSTALL_RPATH "$ORIGIN/lib")

# Root filesystem for cross-building.
if(FLUTTER_TARGET_PLATFORM_SYSROOT)
  set(CMAKE_SYSROOT ${FLUTTER_TARGET_PLATFORM_SYSROOT})
  set(CMAKE_FIND_ROOT_PATH ${CMAKE_SYSROOT})
  set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)
  set(CMAKE_FIND_ROOT_PATH_MODE_PACKAGE ONLY)
  set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)
  set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE ONLY)
endif()

# Define build configuration options.
if(NOT CMAKE_BUILD_TYPE AND NOT CMAKE_CONFIGURATION_TYPES)
  set(CMAKE_BUILD_TYPE "Debug" CACHE
    STRING "Flutter build mode" FORCE)
  set_property(CACHE CMAKE_BUILD_TYPE PROPERTY STRINGS
    "Debug" "Profile" "Release")
endif()

# Compilation settings that should be applied to most targets.
#
# Be cautious about adding new options here, as plugins use this function by
# default. In most cases, you should add new options to specific targets instead
# of modifying this function.
function(APPLY_STANDARD_SETTINGS TARGET)
  target_compile_features(${TARGET} PUBLIC cxx_std_14)
  target_compile_options(${TARGET} PRIVATE -Wall -Werror)
  target_compile_options(${TARGET} PRIVATE "$<$<NOT:$<CONFIG:Debug>>:-O3>")
  target_compile_definitions(${TARGET} PRIVATE "$<$<NOT:$<CONFIG:Debug>>:NDEBUG>")
endfunction()

# Flutter library and tool build rules.
set(FLUTTER_MANAGED_DIR "${CMAKE_CURRENT_SOURCE_DIR}/flutter")
add_subdirectory(${FLUTTER_MANAGED_DIR})

# System-level dependencies.
find_package(PkgConfig REQUIRED)
pkg_check_modules(GTK REQUIRED IMPORTED_TARGET gtk+-3.0)

# Application build; see runner/CMakeLists.txt.
add_subdirectory("runner")

# Run the Flutter tool portions of the build. This must not be removed.
add_dependencies(${BINARY_NAME} flutter_assemble)

# Only the install-generated bundle's copy of the executable will launch
# correctly, since the resources must in the right relative locations. To avoid
# people trying to run the unbundled copy, put it in a subdirectory instead of
# the default top-level location.
set_target_properties(${BINARY_NAME}
  PROPERTIES
  RUNTIME_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}/intermediates_do_not_run"
)


# Generated plugin build rules, which manage building the plugins and adding
# them to the application.
include(flutter/generated_plugins.cmake)

target_link_libraries(${BINARY_NAME} PRIVATE ${MIMALLOC_LIB})

# === Patched libwebrtc ===
# flutter_webrtc bundles the libwebrtc its build downloads. The one that
# `just libwebrtc` built takes its place in the bundle, once verify.cmake
# found it to be built from this checkout for the interface the plugin is
# compiled and linked against, which stays the download's.
set(PATCHED_LIBWEBRTC_RELEASE "${FLUTTER_TARGET_PLATFORM}-release")
set(PATCHED_LIBWEBRTC_ARCHIVE
  "${CMAKE_CURRENT_SOURCE_DIR}/libwebrtc/libwebrtc-${PATCHED_LIBWEBRTC_RELEASE}.zip")
# The library is linked against the Flatpak's runtime, so a build outside of it
# on a system with an older glibc could bundle it and not load it.
set(PATCHED_LIBWEBRTC_USABLE FALSE)
if(EXISTS "${PATCHED_LIBWEBRTC_ARCHIVE}")
  set(PATCHED_LIBWEBRTC_USABLE TRUE)
  set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${PATCHED_LIBWEBRTC_ARCHIVE}")
  file(ARCHIVE_EXTRACT INPUT "${PATCHED_LIBWEBRTC_ARCHIVE}"
    DESTINATION "${CMAKE_BINARY_DIR}/patched_libwebrtc_manifest"
    PATTERNS "${PATCHED_LIBWEBRTC_RELEASE}/manifest.json")
  set(PATCHED_LIBWEBRTC_MANIFEST
    "${CMAKE_BINARY_DIR}/patched_libwebrtc_manifest/${PATCHED_LIBWEBRTC_RELEASE}/manifest.json")
  execute_process(COMMAND getconf GNU_LIBC_VERSION
    OUTPUT_VARIABLE BUILD_GLIBC OUTPUT_STRIP_TRAILING_WHITESPACE ERROR_QUIET)
  string(REGEX REPLACE "^glibc " "" BUILD_GLIBC "${BUILD_GLIBC}")
  # An archive without the entry is left for verify.cmake to refuse.
  if(EXISTS "${PATCHED_LIBWEBRTC_MANIFEST}" AND BUILD_GLIBC)
    file(READ "${PATCHED_LIBWEBRTC_MANIFEST}" PATCHED_LIBWEBRTC_NEEDS)
    string(JSON PATCHED_LIBWEBRTC_GLIBC ERROR_VARIABLE PATCHED_LIBWEBRTC_NO_GLIBC
      GET "${PATCHED_LIBWEBRTC_NEEDS}" library glibc)
    if(NOT PATCHED_LIBWEBRTC_NO_GLIBC AND BUILD_GLIBC VERSION_LESS PATCHED_LIBWEBRTC_GLIBC)
      set(PATCHED_LIBWEBRTC_USABLE FALSE)
    endif()
  endif()
endif()
if(PATCHED_LIBWEBRTC_USABLE)
  set(LIBWEBRTC_TOOL_DIR "${CMAKE_CURRENT_SOURCE_DIR}/../tool/libwebrtc")
  set(FLUTTER_WEBRTC_THIRD_PARTY
    "${CMAKE_CURRENT_SOURCE_DIR}/flutter/ephemeral/.plugin_symlinks/flutter_webrtc/third_party")
  set(PATCHED_LIBWEBRTC_DIR "${CMAKE_BINARY_DIR}/patched_libwebrtc")
  set(PATCHED_LIBWEBRTC "${PATCHED_LIBWEBRTC_DIR}/libwebrtc.so")
  string(REPLACE "linux-" "" PATCHED_LIBWEBRTC_CPU "${FLUTTER_TARGET_PLATFORM}")
  file(GLOB LIBWEBRTC_PATCHES CONFIGURE_DEPENDS "${LIBWEBRTC_TOOL_DIR}/patches/*.patch")
  add_custom_command(
    OUTPUT "${PATCHED_LIBWEBRTC}"
    COMMAND ${CMAKE_COMMAND} -E rm -rf "${PATCHED_LIBWEBRTC_RELEASE}" libwebrtc.so
    COMMAND ${CMAKE_COMMAND} -E tar xf "${PATCHED_LIBWEBRTC_ARCHIVE}"
    COMMAND ${CMAKE_COMMAND}
      "-DUNPACKED=${PATCHED_LIBWEBRTC_DIR}/${PATCHED_LIBWEBRTC_RELEASE}"
      -DTARGET_OS=linux
      "-DTARGET_CPU=${PATCHED_LIBWEBRTC_CPU}"
      "-DPLUGIN_THIRD_PARTY=${FLUTTER_WEBRTC_THIRD_PARTY}"
      "-DNM=${CMAKE_NM}"
      -P "${LIBWEBRTC_TOOL_DIR}/verify.cmake"
    # Only what passed is there to bundle.
    COMMAND ${CMAKE_COMMAND} -E copy
      "${PATCHED_LIBWEBRTC_RELEASE}/lib/libwebrtc.so" libwebrtc.so
    WORKING_DIRECTORY "${PATCHED_LIBWEBRTC_DIR}"
    DEPENDS
      "${PATCHED_LIBWEBRTC_ARCHIVE}"
      "${FLUTTER_WEBRTC_THIRD_PARTY}/libwebrtc_version.ini"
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
  list(FILTER PLUGIN_BUNDLED_LIBRARIES EXCLUDE REGEX "/libwebrtc\\.so$")
  list(APPEND PLUGIN_BUNDLED_LIBRARIES "${PATCHED_LIBWEBRTC}")
elseif(DEFINED ENV{METEOR_REQUIRE_PATCHED_LIBWEBRTC})
  message(FATAL_ERROR
    "${PATCHED_LIBWEBRTC_ARCHIVE} is missing, or needs a newer glibc than "
    "this build has. Build it with `just libwebrtc`.")
elseif(EXISTS "${PATCHED_LIBWEBRTC_ARCHIVE}")
  message(WARNING
    "Bundling flutter_webrtc's libwebrtc, which captures no camera in a "
    "Flatpak and no screen on Wayland: the one in "
    "${PATCHED_LIBWEBRTC_ARCHIVE} needs glibc ${PATCHED_LIBWEBRTC_GLIBC}, the "
    "Flatpak runtime's, and this system has ${BUILD_GLIBC}.")
else()
  message(WARNING
    "Bundling flutter_webrtc's libwebrtc, which captures no camera in a "
    "Flatpak and no screen on Wayland, as ${PATCHED_LIBWEBRTC_ARCHIVE} is "
    "missing. Build it with `just libwebrtc`.")
endif()


# === Installation ===
# By default, "installing" just makes a relocatable bundle in the build
# directory.
set(BUILD_BUNDLE_DIR "${PROJECT_BINARY_DIR}/bundle")
if(CMAKE_INSTALL_PREFIX_INITIALIZED_TO_DEFAULT)
  set(CMAKE_INSTALL_PREFIX "${BUILD_BUNDLE_DIR}" CACHE PATH "..." FORCE)
endif()

# Start with a clean build bundle directory every time.
install(CODE "
  file(REMOVE_RECURSE \"${BUILD_BUNDLE_DIR}/\")
  " COMPONENT Runtime)

set(INSTALL_BUNDLE_DATA_DIR "${CMAKE_INSTALL_PREFIX}/data")
set(INSTALL_BUNDLE_LIB_DIR "${CMAKE_INSTALL_PREFIX}/lib")

install(TARGETS ${BINARY_NAME} RUNTIME DESTINATION "${CMAKE_INSTALL_PREFIX}"
  COMPONENT Runtime)

install(FILES "${FLUTTER_ICU_DATA_FILE}" DESTINATION "${INSTALL_BUNDLE_DATA_DIR}"
  COMPONENT Runtime)

install(FILES "${CMAKE_CURRENT_SOURCE_DIR}/icons/hicolor/256x256/apps/${APPLICATION_ID}.png"
  DESTINATION "${INSTALL_BUNDLE_DATA_DIR}" RENAME "app_icon.png"
  COMPONENT Runtime)

install(FILES "${FLUTTER_LIBRARY}" DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
  COMPONENT Runtime)

foreach(bundled_library ${PLUGIN_BUNDLED_LIBRARIES})
  install(FILES "${bundled_library}"
    DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
    COMPONENT Runtime)
endforeach(bundled_library)

# Copy the native assets provided by the build.dart from all packages.
set(NATIVE_ASSETS_DIR "${PROJECT_BUILD_DIR}native_assets/linux/")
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
if(NOT CMAKE_BUILD_TYPE MATCHES "Debug")
  install(FILES "${AOT_LIBRARY}" DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
    COMPONENT Runtime)
endif()
