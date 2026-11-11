# Checks an unpacked libwebrtc archive before the app bundles it in place of
# the one flutter_webrtc downloads, and fails the build unless it is the
# library this repository and this flutter_webrtc ask for:
#
#   cmake -DUNPACKED=<dir with manifest.json and lib/> -DTARGET_OS=<linux|windows>
#     -DTARGET_CPU=<x64|arm64> -DPLUGIN_THIRD_PARTY=<flutter_webrtc's third_party>
#     -DNM=<nm, for Linux> -DDUMPBIN=<dumpbin, for Windows> -P verify.cmake
#
# build.py writes the manifest, and computes the two digests the same way.
cmake_minimum_required(VERSION 3.19)

# `flutter build` shows only the lines of a failed build that have "error: ".
function(fail)
  foreach(line IN LISTS ARGN)
    message(NOTICE "error: libwebrtc archive: ${line}")
  endforeach()
  if(TARGET_OS STREQUAL "windows")
    set(recipe "just libwebrtc-windows")
  else()
    set(recipe "just libwebrtc")
  endif()
  message(FATAL_ERROR
    "The libwebrtc archive is not the one this build needs. "
    "Build it anew with `${recipe}`.")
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

string(JSON found ERROR_VARIABLE no_os GET "${MANIFEST}" os)
expect("the OS" "${found}" "${TARGET_OS}")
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
  build.py fetch.py windows.py sources.json exports.txt ${patches})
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
expect_pinned("the LLVM release" "llvm;version" "llvm;version")
if(TARGET_OS STREQUAL "windows")
  expect_pinned("the MSVC version" "toolchain;msvc" "windows;msvc")
  expect_pinned("the Windows SDK version" "toolchain;sdk" "windows;sdk")
  expect_pinned("the MSVC and Windows SDK files" "toolchain;toolchain" "windows;toolchain")
  expect_pinned("clang's runtime for Windows" "llvm;runtime_sha256"
    "windows;runtimes;${TARGET_CPU};sha256")
endif()

if(TARGET_OS STREQUAL "windows")
  set(LIBRARY "${UNPACKED}/lib/libwebrtc.dll")
else()
  set(LIBRARY "${UNPACKED}/lib/libwebrtc.so")
endif()
if(NOT EXISTS "${LIBRARY}")
  fail(${MISMATCHES} "it has no ${LIBRARY}")
endif()
file(SHA256 "${LIBRARY}" expected)
string(JSON found GET "${MANIFEST}" library sha256)
expect("the library's SHA-256" "${found}" "${expected}")

# What `dumpbin <option>` writes of a file, with LF line ends.
function(dumpbin result option file)
  execute_process(
    COMMAND "${DUMPBIN}" -nologo ${option} "${file}"
    OUTPUT_VARIABLE listing RESULT_VARIABLE dumpbin_failed ERROR_VARIABLE dumpbin_error)
  if(dumpbin_failed)
    fail("dumpbin ${option} failed on ${file}: ${dumpbin_error}${listing}")
  endif()
  string(REPLACE "\r" "" listing "${listing}")
  set(${result} "${listing}" PARENT_SCOPE)
endfunction()

# The names `dumpbin /exports` lists for a library or a DLL.
function(dumpbin_exports result file)
  dumpbin(listing -exports "${file}")
  # No name has these, and CMake would not split a line with one of them.
  string(REGEX REPLACE "[][;]" "_" listing "${listing}")
  string(REPLACE "\n" ";" lines "${listing}")
  set(names "")
  foreach(line IN LISTS lines)
    # An import library lists a name and how it reads, a DLL its ordinal,
    # hint and address before the name.
    # Each match clears what the one before found, so they are not or-ed.
    if(line MATCHES "^ +[0-9]+ +[0-9A-F]+ +[0-9A-F]+ +([^ ]+)")
      list(APPEND names "${CMAKE_MATCH_1}")
    elseif(line MATCHES "^           +([^ (]+)( \\(.*\\))?$")
      list(APPEND names "${CMAKE_MATCH_1}")
    endif()
  endforeach()
  set(${result} "${names}" PARENT_SCOPE)
endfunction()

if(TARGET_OS STREQUAL "windows")
  # The plugin is linked against the import library of flutter_webrtc's DLL,
  # so this one has to export every function that names.
  dumpbin_exports(imported "${PLUGIN_THIRD_PARTY}/libwebrtc/lib/libwebrtc.dll.lib")
  dumpbin_exports(exported "${LIBRARY}")
  if(NOT imported)
    fail("found no function in flutter_webrtc's libwebrtc.dll.lib")
  endif()
  foreach(name IN LISTS imported)
    if(NOT name IN_LIST exported)
      list(APPEND MISMATCHES "the library does not export ${name}, which flutter_webrtc imports")
    endif()
  endforeach()

  dumpbin(headers -headers "${LIBRARY}")
  if(TARGET_CPU STREQUAL "arm64")
    set(machine "AA64")
  else()
    set(machine "8664")
  endif()
  if(NOT headers MATCHES "\n +([0-9A-F]+) machine \\(")
    fail("dumpbin found no machine in the headers of ${LIBRARY}")
  endif()
  expect("the machine of the DLL" "${CMAKE_MATCH_1}" "${machine}")

  # The C and C++ runtime is linked in, so the one the app ships, however old,
  # is not this DLL's; any DLL it loads that Windows does not have would have
  # to ship along.
  dumpbin(dependents -dependents "${LIBRARY}")
  string(REGEX MATCHALL "\n +[^ \n]+\\.[dD][lL][lL]" loads "${dependents}")
  file(STRINGS "${CMAKE_CURRENT_LIST_DIR}/windows-dependents.txt" known)
  set(loaded "")
  foreach(load IN LISTS loads)
    string(STRIP "${load}" load)
    string(TOLOWER "${load}" load)
    list(APPEND loaded "${load}")
    if(NOT load IN_LIST known)
      list(APPEND MISMATCHES
        "the library loads ${load}, which is not in windows-dependents.txt")
    endif()
  endforeach()
  if(NOT loaded)
    fail("dumpbin found no DLL that ${LIBRARY} loads")
  endif()
else()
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
endif()

if(MISMATCHES)
  fail(${MISMATCHES})
endif()
