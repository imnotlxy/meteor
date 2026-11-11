# Unpacks the archive `just libwebrtc` or `just libwebrtc-windows` built,
# checks it with verify.cmake and puts its library at <result>, for the app's
# bundle to take in place of flutter_webrtc's; the target patched_libwebrtc
# does that when anything the check reads changed:
#
#   bundle_patched_libwebrtc(<result> <linux|windows> <x64|arm64> <archive>
#     <release> <flutter_webrtc's third_party>)
#
# The headers the plugin compiles against are tracked by their digest, which
# interface.cmake writes anew on every build when it changed, as a header
# that changes, comes or goes would not make the library out of date.
function(bundle_patched_libwebrtc result os cpu archive release third_party)
  set(tool "${CMAKE_CURRENT_FUNCTION_LIST_DIR}")
  set(directory "${CMAKE_BINARY_DIR}/patched_libwebrtc")
  set(interface "${directory}/interface.sha256")
  if(os STREQUAL "windows")
    set(name libwebrtc.dll)
    get_filename_component(linker_dir "${CMAKE_LINKER}" DIRECTORY)
    find_program(DUMPBIN dumpbin HINTS "${linker_dir}" REQUIRED)
    set(inspector "-DDUMPBIN=${DUMPBIN}")
    set(plugin_inputs "${third_party}/libwebrtc/lib/libwebrtc.dll.lib")
  else()
    set(name libwebrtc.so)
    set(inspector "-DNM=${CMAKE_NM}")
    set(plugin_inputs "")
  endif()
  set(library "${directory}/${name}")
  file(GLOB patches CONFIGURE_DEPENDS "${tool}/patches/*.patch")
  file(MAKE_DIRECTORY "${directory}")

  add_custom_target(patched_libwebrtc_interface
    COMMAND ${CMAKE_COMMAND}
      "-DPLUGIN_THIRD_PARTY=${third_party}" "-DOUTPUT=${interface}"
      -P "${tool}/interface.cmake"
    BYPRODUCTS "${interface}"
    VERBATIM)
  add_custom_command(
    OUTPUT "${library}"
    COMMAND ${CMAKE_COMMAND} -E rm -rf "${release}" "${name}"
    COMMAND ${CMAKE_COMMAND} -E tar xf "${archive}"
    COMMAND ${CMAKE_COMMAND}
      "-DUNPACKED=${directory}/${release}"
      "-DTARGET_OS=${os}"
      "-DTARGET_CPU=${cpu}"
      "-DPLUGIN_THIRD_PARTY=${third_party}"
      "${inspector}"
      -P "${tool}/verify.cmake"
    # Only what passed is there to bundle.
    COMMAND ${CMAKE_COMMAND} -E copy "${release}/lib/${name}" "${name}"
    WORKING_DIRECTORY "${directory}"
    DEPENDS
      "${archive}"
      "${interface}"
      "${third_party}/libwebrtc_version.ini"
      ${plugin_inputs}
      "${tool}/bundle.cmake"
      "${tool}/digest.cmake"
      "${tool}/verify.cmake"
      "${tool}/windows-dependents.txt"
      "${tool}/build.py"
      "${tool}/fetch.py"
      "${tool}/windows.py"
      "${tool}/sources.json"
      "${tool}/exports.txt"
      ${patches}
    VERBATIM)
  add_custom_target(patched_libwebrtc DEPENDS "${library}")
  add_dependencies(patched_libwebrtc patched_libwebrtc_interface)
  set(${result} "${library}" PARENT_SCOPE)
endfunction()
