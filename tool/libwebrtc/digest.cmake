# The digest that build.py's listing_digest computes: of `sha256  name` lines
# of the named files, which are relative to BASE, each read with LF line ends
# as Windows checkouts and flutter_webrtc's Windows release have CRLF.
function(listing_digest result base)
  set(names ${ARGN})
  list(SORT names COMPARE STRING)
  set(listing "")
  foreach(name IN LISTS names)
    file(READ "${base}/${name}" text)
    string(REPLACE "\r\n" "\n" text "${text}")
    string(SHA256 digest "${text}")
    string(APPEND listing "${digest}  ${name}\n")
  endforeach()
  string(SHA256 digest "${listing}")
  set(${result} "${digest}" PARENT_SCOPE)
endfunction()

# The digest of the headers flutter_webrtc compiles against, under
# PLUGIN_THIRD_PARTY.
function(interface_digest result plugin_third_party)
  set(include "${plugin_third_party}/libwebrtc/include")
  file(GLOB_RECURSE headers RELATIVE "${include}" "${include}/*")
  listing_digest(digest "${include}" ${headers})
  set(${result} "${digest}" PARENT_SCOPE)
endfunction()
