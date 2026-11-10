# The patched libwebrtc for Linux

flutter_webrtc downloads a prebuilt `libwebrtc.so` that cannot reach a camera from inside a Flatpak or a screen on Wayland. `tool/libwebrtc` builds the same library from the same sources with the patches in `tool/libwebrtc/patches`, and Linux builds bundle that one instead. The plugin itself is unchanged: it still compiles and links against its download, and `linux/CMakeLists.txt` only swaps the file that goes into the bundle. What the patches add is described in [calls.md](calls.md#linux-capture).

## Building it

```sh
just flatpak-deps            # the GNOME SDK the build runs in, once
just libwebrtc               # for the host's architecture
just libwebrtc x86_64        # for another one, which needs that architecture's GNOME SDK:
                             # flatpak install --user flathub org.gnome.Sdk/x86_64/51
```

writes `linux/libwebrtc/libwebrtc-linux-<arm64|x64>-release.zip`, which is not checked in. `flutter build linux` and the `just flatpak*` recipes pick the archive up from there. Without it, `flutter build linux` warns and bundles flutter_webrtc's library, and the Flatpak build fails.

## What a build takes

The archive has a `manifest.json` next to the library: the architecture, the wrapper's release and commit, WebRTC's commit, a digest of `build.py`, `fetch.py`, `sources.json`, `exports.txt` and the patches, a digest of the wrapper's headers, the library's SHA-256, `meteor_*` exports and the glibc it needs, the LLVM archive's SHA-256, and the ref and commit of each Flatpak SDK it was built with.

Every Linux build runs `tool/libwebrtc/verify.cmake` on the archive before bundling its library, and fails with `error: libwebrtc archive: …` lines unless

- the architecture is the build's,
- the release is the `binary_version` of the flutter_webrtc in use, and the headers are the ones that flutter_webrtc has,
- the digest of the files under `tool/libwebrtc` is that of the checkout,
- the library has the SHA-256 the manifest names, and exports every function in `exports.txt`.

So an archive from before a change to the patches or to flutter_webrtc, one built elsewhere from other sources, or flutter_webrtc's own, is refused, and `just libwebrtc` has to run again. The check tells that an archive belongs to this checkout, not who built it: the archive has no signature.

Sources and build output go to `~/.cache/meteor-libwebrtc` (about 3.5 GB for one architecture, 4.7 GB for both), or to the directory given as the second argument. A second run only fetches and builds what changed. It trusts what the directory holds: a checkout is taken by the commit its `HEAD` names and the unpacked LLVM by the stamp left when it was unpacked, neither is read again. A build that is to be checked against its pins starts from an empty directory.

## What the build uses

- No depot_tools, gclient, or Chromium-provided compiler, Rust or sysroot. `fetch.py` fetches each repository named in `sources.json` at its pinned commit, shallow, and of the large Chromium trees only the listed directories. Git checks the commits by their hashes.
- The upstream GN build files, run by `gn` built from its pinned source, and `ninja`.
- clang and lld from the LLVM release archive pinned in `sources.json` (23.1.5) and checked against its SHA-256. This WebRTC's build files pass flags that need clang 23, and nothing is done to build with an older one. The same host compiler builds for both architectures; for the other one only its runtime libraries are taken from that architecture's archive.
- The GNOME SDK 51 Flatpak runtime, the one the Flatpak is built with, as the environment the build runs in (Python, git, ninja, zstd, pkg-config) and as what the library is linked against, so that the host's distribution does not matter. The library therefore needs a glibc about as new as that runtime's, which the Flatpak has. The manifest names the version, and `flutter build linux` on a system with an older one warns and bundles flutter_webrtc's library instead, as it does without an archive; the Flatpak build fails there too. For another architecture the same SDK of that architecture is the sysroot.

`sources.json` names the SDK by its branch, not by a commit: the branch is what the Flatpak runs on, and Flatpak updates it in place. `build.py` ends before it fetches anything when the SDK it runs in, or the one given as the sysroot, is another runtime or of another branch or architecture. The manifest names the ref and the commit of each SDK a library was built with.

## Updating

`sources.json` pins the commits of the wrapper (webrtc-sdk/libwebrtc), of its WebRTC branch and of every entry of that WebRTC's `DEPS` file that a Linux build reads. When flutter_webrtc moves to another libwebrtc release, set the wrapper and WebRTC commits to that release's, copy the commits of the listed paths from the new `DEPS`, and rebase the patches. The library must stay the one the plugin was compiled against, as only the bundled file is swapped.

`build.py` applies the wrapper's own WebRTC patches first, in the order of its release build, then `patches/*.patch` in name order:

- `0001` leaves the wrapper's tests out of a build without tests.
- `0002` changes WebRTC's PipeWire camera capture: a session over a given connection, cameras chosen by node, cameras that come and go, formats with one data block per plane.
- `0003` closes a ScreenCast session whose creation was not answered yet.
- `0004` adds the Camera and ScreenCast portal code and the `meteor_*` functions to the wrapper.
- `0005` makes a ScreenCast portal say whether the user or an error refused CreateSession and SelectSources, as it did for Start, and ask for the source types the portal has: monitors, windows or both.

The functions the app looks up are listed in `exports.txt`. The build fails when the library exports others, and a Dart test when the app looks up others.

## Tests

```sh
tool/libwebrtc/test/gate.py     # verify.cmake against archives made for the test
tool/libwebrtc/test/sdk.py      # which SDKs build.py takes
just libwebrtc-test             # the built library against a portal the test plays
just libwebrtc-desktop-test     # the built library against a headless desktop
```

Each takes the names of checks to run only those, exits with 77 and a reason where it cannot run, and is also run by `flutter test` (`test/tool/libwebrtc_test.dart`), which shows the reason as a skip.

- `gate.py` needs `cmake`, `cc` and `nm`, and no built library.
- `sdk.py` needs nothing but Python. It covers that the SDK is taken at any commit of its branch, and refused when it is another runtime, branch or architecture.
- `libwebrtc-test` (`run.py`, `portal_test.cc`) needs the archive for the host's architecture and the GNOME SDK. Inside the SDK's sandbox it compiles the test against the library and gives every check a session bus on which the test itself is `org.freedesktop.portal.Desktop`. It covers how a request ends when the portal denies, has no camera, is not there, goes away at each step, or the bus goes away, when PipeWire goes away before the cameras are listed, when a share is closed or loses its portal while opening, and when the user or an error refuses a share at each step. It also covers the source types a share asks for by those the portal has, and a shared window that is closed.
- `libwebrtc-desktop-test` (`desktop.py`, `desktop_test.cc`) also needs `sway`, `swaybg`, `pipewire` with `pw-cli`, `wireplumber`, `xdg-desktop-portal` with its wlr and GTK backends, and `gdbus` on the host. Every check gets a desktop that has nothing of the user's session. It covers the picture of a camera and of a shared screen by its colour, cameras that come and go, a camera after PipeWire restarted, and a share whose output is unplugged.

The library for the other architecture is not run by any of these.
