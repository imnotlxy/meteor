# Writes the digest of the headers flutter_webrtc compiles against to OUTPUT,
# and leaves OUTPUT untouched while it stays the same, so that bundle.cmake
# checks the archive again when a header changes, comes or goes, and only
# then:
#
#   cmake -DPLUGIN_THIRD_PARTY=<flutter_webrtc's third_party> -DOUTPUT=<file>
#     -P interface.cmake
cmake_minimum_required(VERSION 3.19)
include("${CMAKE_CURRENT_LIST_DIR}/digest.cmake")

interface_digest(digest "${PLUGIN_THIRD_PARTY}")
set(written "")
if(EXISTS "${OUTPUT}")
  file(READ "${OUTPUT}" written)
endif()
if(NOT written STREQUAL digest)
  file(WRITE "${OUTPUT}" "${digest}")
endif()
