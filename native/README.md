# Rust Crates

This folder contains Rust crates. Entry point of the Rust logic is the `hub` library crate. The app's build hook (`hook/build.dart`, using `packages/meteor_cargo`) compiles it with cargo whenever Flutter builds the app, Flutter bundles it as the `package:meteor/hub` native asset, and Dart binds to it through `@Native` declarations against the hand-written FFI layer in `hub/src/ffi`.

- Do NOT change the name of the `hub` crate. The build hook expects the entry library crate to be located at `native/hub`.
- You CAN name crates other than `hub` as you want.
