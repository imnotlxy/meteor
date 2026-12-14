# Developer documentation

Start with [`AGENTS.md`](../AGENTS.md) for the architecture and the coding rules, then:

- [Building](building.md): the Rust toolchain and targets, Cargo environment variables, iOS and macOS signing.
- [Android release](android-release.md): where release APKs and app bundles can be built, how they are signed, and how.
- [Building from mirrors](mirrors.md): mirror settings of the tools, and `just prefetch` for the downloads that have none.
- [The surface between Rust and Dart](ffi.md): adding a command, an event or a field, and the Dart generated from them.
- [Testing](testing.md): Rust tests with nextest, tests against a real homeserver, end-to-end scenarios.
- [Test camera on macOS](test-camera.md): a virtual camera for the QR scanner and calls on Macs without one.
- [Call testing](calls.md): the throwaway MatrixRTC environment and the call tests that use it.
- [Patched libwebrtc](libwebrtc.md): building the Linux libwebrtc that captures through the portals.
- [Push notifications](push.md): UnifiedPush on Android and Linux, and how its gateway is picked.
- [System integration](system-integration.md): single instance and opening `matrix:` links.
- [App lock](app-lock.md): where the lock lives, what it hides, and its native parts.
- [Backups and device transfer](backups.md): why no platform backs up or transfers the data directory, and how each keeps it out.
- [Packaging](packaging.md): the Windows MSIX and the Flatpak.
- [Licenses](licenses.md): the license list in the app, and how the Rust crates' licenses get into it.
