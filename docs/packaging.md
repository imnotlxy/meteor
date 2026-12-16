# Packaging

## Flatpak

Run from the repository root with [just](https://github.com/casey/just):

- `just flatpak-deps` installs the runtimes the build needs; run it once.
- `just libwebrtc` builds the patched libwebrtc the Flatpak must bundle ([libwebrtc.md](libwebrtc.md)); run it once, and again when `tool/libwebrtc` changes.
- `just flatpak-install` builds and installs Meteor for the current user; then `flatpak run cc.lxy.meteor`.
- `just flatpak` only builds, and `just flatpak-bundle` packages a single-file `meteor.flatpak`.
- `just flatpak-download`, then `just flatpak-offline`, builds without network.
- A release adds its `<release>` to `flatpak/cc.lxy.meteor.metainfo.xml` by hand, newest first; `flutter test` fails until the newest one is the version in `pubspec.yaml`, which Android, the about page and the User-Agent take at build time.
- `just flatpak-sources` regenerates `flatpak/generated-sources` after a lock file or the Flutter version changes; `flutter test` fails until you do.

The sandbox has no device but the GPU and nothing on the system bus, and calls need neither: sound goes through the PulseAudio socket, cameras and shared screens come from the portals ([calls.md](calls.md#linux-capture)), and a call connects without NetworkManager, only not telling the SFU what kind of network it is on. `flutter test` fails when the manifest asks for more.
