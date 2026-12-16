# Checks an unpacked libwebrtc archive before the app bundles it in place of
# the one flutter_webrtc downloads, and fails the build unless it is the
# library this repository and this flutter_webrtc ask for:
#
#   cmake -DUNPACKED=<dir with manifest.json and lib/> -DTARGET_CPU=<x64|arm64>
#     -DPLUGIN_THIRD_PARTY=<flutter_webrtc's third_party> -DNM=<nm>
#     -P verify.cmake
#
# build.py writes the manifest, and computes the two digests the same way.
cmake_minimum_required(VERSION 3.19)

# `flutter build` shows only the lines of a failed build that have "error: ".
function(fail)
  foreach(line IN LISTS ARGN)
    message(NOTICE "error: libwebrtc archive: ${line}")
  endforeach()
  message(FATAL_ERROR
    "The libwebrtc archive is not the one this build needs. "
    "Build it anew with `just libwebrtc`.")
endfunction()

set(MANIFEST_FILE "${UNPACKED}/manifest.json")
if(NOT EXISTS "${MANIFEST_FILE}")
  fail("it has no manifest.json, so build.py did not build it")
endif()
file(READ "${MANIFEST_FILE}" MANIFEST)

include("${CMAKE_CURRENT_LIST_DIR}/digest.cmake")

set(MISMATCHES "")
function(expect what found expected)
  if(NOT found STREQUAL expected)
    list(APPEND MISMATCHES "${what}: it has ${found}, expected ${expected}")
    set(MISMATCHES "${MISMATCHES}" PARENT_SCOPE)
  endif()
endfunction()

string(JSON found GET "${MANIFEST}" cpu)
expect("the architecture" "${found}" "${TARGET_CPU}")

# The release flutter_webrtc downloads, compiles and links against.
file(STRINGS "${PLUGIN_THIRD_PARTY}/libwebrtc_version.ini" version_line
  REGEX "^[ \t]*binary_version[ \t]*=")
string(REGEX REPLACE "^[^=]*=[ \t]*" "" PLUGIN_RELEASE "${version_line}")
string(STRIP "${PLUGIN_RELEASE}" PLUGIN_RELEASE)
string(JSON found GET "${MANIFEST}" wrapper tag)
expect("the release of flutter_webrtc's libwebrtc" "${found}" "${PLUGIN_RELEASE}")

interface_digest(expected "${PLUGIN_THIRD_PARTY}")
string(JSON found GET "${MANIFEST}" interface)
expect("the headers flutter_webrtc is compiled against" "${found}" "${expected}")

file(GLOB patches RELATIVE "${CMAKE_CURRENT_LIST_DIR}"
  "${CMAKE_CURRENT_LIST_DIR}/patches/*.patch")
listing_digest(expected "${CMAKE_CURRENT_LIST_DIR}"
  build.py fetch.py sources.json exports.txt ${patches})
string(JSON found GET "${MANIFEST}" inputs)
expect("the sources and patches under tool/libwebrtc" "${found}" "${expected}")

# What sources.json pins, which the digest of the inputs above already covers,
# named again in the manifest; compared so that a manifest that tells
# otherwise is not taken either.
file(READ "${CMAKE_CURRENT_LIST_DIR}/sources.json" SOURCES)
function(expect_pinned what manifest_path sources_path)
  string(JSON found ERROR_VARIABLE missing GET "${MANIFEST}" ${manifest_path})
  string(JSON expected GET "${SOURCES}" ${sources_path})
  expect("${what}" "${found}" "${expected}")
  set(MISMATCHES "${MISMATCHES}" PARENT_SCOPE)
endfunction()
expect_pinned("the wrapper's commit" "wrapper;commit" "wrapper;commit")
expect_pinned("WebRTC's commit" "webrtc;commit" "webrtc;commit")

set(LIBRARY "${UNPACKED}/lib/libwebrtc.so")
if(NOT EXISTS "${LIBRARY}")
  fail(${MISMATCHES} "it has no ${LIBRARY}")
endif()
file(SHA256 "${LIBRARY}" expected)
string(JSON found GET "${MANIFEST}" library sha256)
expect("the library's SHA-256" "${found}" "${expected}")

# Without these the app falls back to captures that do not work in a
# Flatpak or on Wayland, and says nothing.
execute_process(
  COMMAND "${NM}" --dynamic --defined-only "${LIBRARY}"
  OUTPUT_VARIABLE symbols RESULT_VARIABLE nm_failed ERROR_VARIABLE nm_error)
if(nm_failed)
  fail("could not list what libwebrtc.so exports: ${nm_error}")
endif()
file(STRINGS "${CMAKE_CURRENT_LIST_DIR}/exports.txt" exports)
foreach(export IN LISTS exports)
  if(NOT symbols MATCHES " T ${export}\n")
    list(APPEND MISMATCHES "the library does not export ${export}")
  endif()
endforeach()

if(MISMATCHES)
  fail(${MISMATCHES})
endif()
