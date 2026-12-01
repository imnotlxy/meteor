# Rust Crates

This folder contains Rust crates. Entry point of the Rust logic is the `hub` library crate. The app's build hook (`hook/build.dart`, using `packages/meteor_cargo`) compiles it with cargo whenever Flutter builds the app, Flutter bundles it as the `package:meteor/hub` native asset, and Dart binds to it through `@Native` declarations against the C ABI in `hub/src/ffi`. What goes over it, the commands, events and their types, is described once in Rust, and `just ffi-gen` writes the Dart side from that with `meteor-dart-gen`; see [`docs/ffi.md`](../docs/ffi.md).

- Do NOT change the name of the `hub` crate. The build hook expects the entry library crate to be located at `native/hub`.
- You CAN name crates other than `hub` as you want.
