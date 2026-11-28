# Packaging

## Windows MSIX

MSIX is the only supported way to install Meteor on Windows (version 1903 or later). On Windows:

```sh
just msix
```

builds a signed package for the host's architecture into `build/windows`.

- Set `METEOR_MSIX_PFX` and `METEOR_MSIX_PFX_PASSWORD` to sign with a real certificate. Without them the package is signed with a generated test certificate, which a test machine trusts after running, in an administrator PowerShell, `Import-Certificate -FilePath meteor-test.cer -CertStoreLocation Cert:\LocalMachine\TrustedPeople` (the build prints the certificate's path).
- Signing needs network access for the RFC 3161 timestamp from `http://timestamp.digicert.com` (or `METEOR_MSIX_TIMESTAMP_URL`); the build fails without it.
- The package carries the patched libwebrtc.dll ([libwebrtc.md](libwebrtc.md#windows)), which is built on a Linux machine of the same architecture: copy `windows/libwebrtc/libwebrtc-win-<arm64|x64>-release.zip` from `just libwebrtc-windows` there first, as the build fails without it.
- The package carries the GStreamer libraries video is played with and their licences (`licenses\gstreamer`), which the build fetches; see [Building](building.md#gstreamer-on-windows).
- The package version is `major.minor.patch.0`, as the Microsoft Store requires, so a new package only upgrades an installed one after a `patch` bump.

## Flatpak

Run from the repository root with [just](https://github.com/casey/just):

- `just flatpak-deps` installs the runtimes the build needs; run it once.
- `just libwebrtc` builds the patched libwebrtc the Flatpak must bundle ([libwebrtc.md](libwebrtc.md)); run it once, and again when `tool/libwebrtc` changes.
- `just flatpak-install` builds and installs Meteor for the current user; then `flatpak run cc.lxy.meteor`.
- `just flatpak` only builds, and `just flatpak-bundle` packages a single-file `meteor.flatpak`.
- `just flatpak-download`, then `just flatpak-offline`, builds without network.
- A release adds its `<release>` to `flatpak/cc.lxy.meteor.metainfo.xml` by hand, newest first; `flutter test` fails until the newest one is the version in `pubspec.yaml`, which every other platform, the about page and the User-Agent take at build time.
- `just flatpak-sources` regenerates `flatpak/generated-sources` after a lock file or the Flutter version changes; `flutter test` fails until you do.

The sandbox has no device but the GPU and nothing on the system bus, and calls need neither: sound goes through the PulseAudio socket, cameras and shared screens come from the portals ([calls.md](calls.md#linux-capture)), and a call connects without NetworkManager, only not telling the SFU what kind of network it is on. `flutter test` fails when the manifest asks for more.
