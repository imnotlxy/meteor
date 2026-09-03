# Rust Crates

This folder contains Rust crates. Entry point of the Rust logic is the `hub` library crate. These crates are compiled into the Flutter app by the local `rust_builder` plugin (vendored [cargokit](https://github.com/irondash/cargokit)) and exposed to Dart through the hand-written FFI layer in `hub/src/ffi`.

- Do NOT change the name of the `hub` crate. Compilation presets expect the entry library crate to be located at `native/hub`.
- You CAN name crates other than `hub` as you want.
