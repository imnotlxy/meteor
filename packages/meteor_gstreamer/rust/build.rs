fn main() {
    // The plugin links this library by name and Dart opens it by name, which
    // only finds the copy already loaded when its soname says so.
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("linux") {
        println!("cargo:rustc-cdylib-link-arg=-Wl,-soname,libmeteor_gstreamer.so");
    }
}
