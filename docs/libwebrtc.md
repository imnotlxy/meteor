# The patched libwebrtc

flutter_webrtc downloads a prebuilt `libwebrtc.so` that cannot reach a camera from inside a Flatpak or a screen on Wayland, and a `libwebrtc.dll` that can end the app when a shared window closes. Both are built here too ([Windows](#windows)). `tool/libwebrtc` builds the same library from the same sources with the patches in `tool/libwebrtc/patches`, and Linux builds bundle that one instead. The plugin itself is unchanged: it still compiles and links against its download, and `linux/CMakeLists.txt` only swaps the file that goes into the bundle. What the patches add is described in [calls.md](calls.md#linux-capture).

## Building it

```sh
just flatpak-deps            # the GNOME SDK the build runs in and its LLVM extension, once
just libwebrtc
```

writes `linux/libwebrtc/libwebrtc-linux-<arm64|x64>-release.zip`, which is not checked in. It builds for the host's architecture only: the extension's clang has no code generator for the other one, so that library is built on a machine of that architecture, and asking for it here fails before anything is fetched. `flutter build linux` and the `just flatpak*` recipes pick the archive up from there. Without it, `flutter build linux` warns and bundles flutter_webrtc's library, and the Flatpak build fails.

## What a build takes

The archive has a `manifest.json` next to the library: the architecture, the wrapper's release and commit, WebRTC's commit, a digest of `build.py`, `fetch.py`, `sources.json`, `exports.txt` and the patches, a digest of the wrapper's headers, the library's SHA-256, `meteor_*` exports and the glibc it needs, and the ref and commit of the Flatpak SDK and of the LLVM extension it was built with.

Every Linux build runs `tool/libwebrtc/verify.cmake` on the archive before bundling its library, and fails with `error: libwebrtc archive: …` lines unless

- the architecture is the build's,
- the release is the `binary_version` of the flutter_webrtc in use, and the headers are the ones that flutter_webrtc has,
- the digest of the files under `tool/libwebrtc` is that of the checkout, and the wrapper's and WebRTC's commits are the ones `sources.json` names,
- the library has the SHA-256 the manifest names, and exports every function in `exports.txt`.

`tool/libwebrtc/bundle.cmake` sets this up for both `linux/CMakeLists.txt` and `windows/CMakeLists.txt`. A build checks the archive again when it, a file under `tool/libwebrtc` or the plugin's version changed, and when a header the plugin compiles against changed, came or went: every build writes the digest of those headers anew where it differs (`interface.cmake`), and the bundled library depends on it.

So an archive from before a change to the patches or to flutter_webrtc, one built elsewhere from other sources, or flutter_webrtc's own, is refused, and `just libwebrtc` has to run again. The check tells that an archive belongs to this checkout, not who built it: the archive has no signature.

Sources and build output go to `~/.cache/meteor-libwebrtc` (about 3.5 GB), or to the directory given as the second argument. A second run only fetches and builds what changed. It trusts what the directory holds: a checkout is taken by the commit its `HEAD` names, and is not read again. A build that is to be checked against its pins starts from an empty directory.

## What the build uses

- No depot_tools, gclient, or Chromium-provided compiler, Rust or sysroot, and no downloaded compiler. `fetch.py` fetches each repository named in `sources.json` at its pinned commit, shallow, and of the large Chromium trees only the listed directories. Git checks the commits by their hashes.
- The upstream GN build files, run by `gn` built from its pinned source, and `ninja`.
- clang and lld from the `org.freedesktop.Sdk.Extension.llvm23` Flatpak extension, which the GNOME SDK has at `/usr/lib/sdk/llvm23`. This WebRTC's build files pass flags that need clang 23, and nothing is done to build with an older one. `clang_version` is the name of the directory the extension has under `lib/clang`.
- The GNOME SDK 51 Flatpak runtime, the one the Flatpak is built with, as the environment the build runs in (Python, git, ninja, pkg-config) and as what the library is linked against, so that the host's distribution does not matter. The library therefore needs a glibc about as new as that runtime's, which the Flatpak has. The manifest names the version, and `flutter build linux` on a system with an older one warns and bundles flutter_webrtc's library instead, as it does without an archive; the Flatpak build fails there too.

`sources.json` names the SDK and the extension by their branches (`51`, `26.08`), not by a commit or a version: Flatpak updates both in place, and a build goes on with whatever the branch has, 23.1.6 as well as 23.1.5. `build.py` ends before it fetches anything when the SDK it runs in is another runtime or of another branch or architecture, or the extension is missing or of another branch. The manifest names the ref and the commit of both as where the library came from; nothing compares them. After an update of the extension the next build compiles everything anew, as ninja would not tell the new compiler from the old.

## Updating

`sources.json` pins the commits of the wrapper (webrtc-sdk/libwebrtc), of its WebRTC branch and of every entry of that WebRTC's `DEPS` file that a Linux build reads. When flutter_webrtc moves to another libwebrtc release, set the wrapper and WebRTC commits to that release's, copy the commits of the listed paths from the new `DEPS`, and rebase the patches. The library must stay the one the plugin was compiled against, as only the bundled file is swapped.

`build.py` applies the wrapper's own WebRTC patches first, in the order of its release build, then `patches/*.patch` in name order:

- `0001` leaves the wrapper's tests out of a build without tests.
- `0002` changes WebRTC's PipeWire camera capture: a session over a given connection, cameras chosen by node, cameras that come and go, formats with one data block per plane.
- `0003` closes a ScreenCast session whose creation was not answered yet.
- `0004` adds the Camera and ScreenCast portal code and the `meteor_*` functions to the wrapper.
- `0005` makes a ScreenCast portal say whether the user or an error refused CreateSession and SelectSources, as it did for Start, and ask for the source types the portal has: monitors, windows or both.
- `0006` makes a desktop capturer post its error, pause and start calls to the signaling thread instead of waiting for them there. Before, a capture thread that met a closed window could still be waiting for such a call, which takes a reference to the capturer, when the last reference went and the destructor waited for that thread, so the call reached an object being destroyed (on Windows `0xc0000409` in `libwebrtc.dll`). The calls of each capture `Start()` began are its own (`desktop_capture_notifications.h`), and `Stop()` ends them on the signaling thread: once it returned none is running or will run, also after the next `Start()`. `Stop()` and the destructor must not run on the capture thread, and a started capturer must be stopped before its last reference goes; the library ends the process otherwise (`RTC_CHECK`), as flutter_webrtc always stops it first. The calls of one capture still come in the order they happened, but a start may now come after the frame that follows it; flutter_webrtc does nothing on any of them.
- `0007` makes a source's `UpdateThumbnail()` return once its picture is taken, so that flutter_webrtc answers a thumbnail request with what that capture found and not with the picture from before. The picker asks again while a source has no picture ([calls.md](calls.md#screen-sharing)).

The wrapper's release builds apply `fix_desktop_capture_compile.patch` on Linux and `allow_176k4_192k_shared_mode_formats.patch` on Windows. Each changes code only the one OS compiles, so both are applied, and both builds use one tree.

The functions the app looks up are listed in `exports.txt`. The build fails when the library exports others, and a Dart test when the app looks up others.

## Tests

```sh
tool/libwebrtc/test/gate.py     # verify.cmake against archives made for the test
tool/libwebrtc/test/notifications.py  # the desktop capturer's notices of 0006
tool/libwebrtc/test/sdk.py      # which SDKs build.py takes
just libwebrtc-test             # the built library against a portal the test plays
just libwebrtc-desktop-test     # the built library against a headless desktop
```

Each takes the names of checks to run only those, exits with 77 and a reason where it cannot run, and is also run by `flutter test` (`test/tool/libwebrtc_test.dart`), which shows the reason as a skip.

- `gate.py` needs `cmake`, `cc` and `nm`, and no built library. It also builds a project that bundles an archive as the app does, and covers that a changed, added or removed header of the plugin makes the build check the archive again, and nothing else does.
- `notifications.py` (`notifications_test.cc`) needs `clang++`, and no built library. It compiles the notices of `0006`, taken from the patch, with ThreadSanitizer against a queue the test drains by hand, and covers a stop before, among and after the notices of a capture, a start right after a stop, and stopping off the signaling thread.
- `sdk.py` needs nothing but Python. It covers that the SDK and the LLVM extension are taken at any commit of their branches, and refused when they are another runtime, branch or architecture or the extension is missing, that the clang version is the one the extension has, and that a build for another architecture is refused.
- `libwebrtc-test` (`run.py`, `portal_test.cc`) needs the archive and the GNOME SDK. Inside the SDK's sandbox it compiles the test against the library and gives every check a session bus on which the test itself is `org.freedesktop.portal.Desktop`. It covers how a request ends when the portal denies, has no camera, is not there, goes away at each step, or the bus goes away, when PipeWire goes away before the cameras are listed, when a share is closed or loses its portal while opening, and when the user or an error refuses a share at each step. It also covers the source types a share asks for by those the portal has, and a shared window that is closed.
- `libwebrtc-desktop-test` (`desktop.py`, `desktop_test.cc`) also needs `sway`, `swaybg`, `pipewire` with `pw-cli`, `wireplumber`, `xdg-desktop-portal` with its wlr and GTK backends, and `gdbus` on the host. Every check gets a desktop that has nothing of the user's session. It covers the picture of a camera and of a shared screen by its colour, cameras that come and go, a camera after PipeWire restarted, and a share whose output is unplugged.

## Windows

```sh
just libwebrtc-windows
```

writes `windows/libwebrtc/libwebrtc-win-<arm64|x64>-release.zip` for the host's architecture (arm64 on aarch64, x64 on x86_64; the other one is built on a machine of that architecture, as for Linux), which `windows/CMakeLists.txt` picks up as `linux/CMakeLists.txt` does its archive: the plugin still compiles and links against its download, and the bundle gets this DLL once `verify.cmake` passed it. Without the archive the build warns and bundles flutter_webrtc's DLL; with `METEOR_REQUIRE_PATCHED_LIBWEBRTC` set, as `tool/msix.dart` does, it fails. On Windows `verify.cmake` checks the same manifest entries and also the MSVC and SDK versions, the toolchain's digest and the runtime archive's SHA-256 against `sources.json`; instead of `exports.txt` it checks, with `dumpbin` of the toolchain that builds the app,

- that the DLL exports every function the plugin's `libwebrtc.dll.lib` names,
- that its machine is the build's (`dumpbin /headers`),
- that every DLL it loads, delay-loaded ones too, is in `windows-dependents.txt` (`dumpbin /dependents`). These are DLLs of Windows, the ones flutter_webrtc's DLL loads. The C and C++ runtime is linked into the DLL, as in flutter_webrtc's, and it loads none of `vcruntime140.dll`, `msvcp140.dll` or the UCRT: the runtime the MSIX package ships for the app is not this DLL's, so its version does not matter here. `build.py` refuses such a DLL already.

The DLL is cross-compiled on Linux, in the same GNOME SDK and with the same pinned sources, LLVM extension and gn as the Linux library, using the extension's `clang-cl` and `lld-link` and the wrapper release's GN arguments for Windows (MSVC's C++ library, as the plugin uses). It was built that way rather than on Windows because nothing else of the build then differs between the two: Windows would need Python, git, ninja and gn of its own, and its build could not run where the Linux one does. What the SDK lacks are three things, all pinned in `sources.json`:

- clang's runtime library for Windows (`clang_rt.builtins-*.lib`), which the extension does not have. It is taken from LLVM's release archive for Windows on that architecture, which is no Flatpak and so is checked against its SHA-256, and linked into a tree of links to the extension, where GN looks for it under the compiler.
- The headers and libraries of MSVC and the Windows SDK, in the versions `sources.json` names (MSVC 14.44.35207, SDK 10.0.26100.0). They are not downloaded: Microsoft publishes them only through the Visual Studio installer. On a Windows machine with the Visual Studio 2022 Build Tools in these versions (the C++ workload for ARM64 and x64), `windows.py` prints the `tar` command that packs them; the build takes the archive with `--toolchain`, by default `~/.cache/meteor-libwebrtc/msvc-sdk.tar`, and refuses it unless the digest of its files is the one `sources.json` names.
- A case-insensitive file system, which Windows headers and sources rely on. Chromium mounts one with FUSE; this build instead gives the unpacked files a lowercase link each, and a link for every other spelling an `#include`, `#pragma comment(lib)` or GN file of the SDK or the sources uses.

The manifest also names the OS, the MSVC and SDK versions with the toolchain's digest and the runtime archive's SHA-256, and has no glibc. The manifest is the build's own account, not a signature: what `verify.cmake` compares tells that an archive was built from this checkout's pins, not that its library is what they would build.

The archive of MSVC and the Windows SDK holds files of a Visual Studio 2022 Build Tools installation, which come under Microsoft's license terms for the Build Tools and the Windows SDK, the same terms as when they build on Windows. It is used on the machine that builds, under the license of whoever installed them there. Nothing in this repository downloads, checks in or ships it, and it must not be passed on: only the DLL built with it is shipped, as any program built with MSVC is.

No test of `tool/libwebrtc/test` runs the DLL. `gate.py` covers `verify.cmake` for Windows with a script that answers like `dumpbin`; the DLL is run by hand on Windows, as described in the pull request that added it.

