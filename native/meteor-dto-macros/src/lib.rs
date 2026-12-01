//! `#[derive(Dart)]`, which lets a type of `meteor-dto` say how it reads in
//! Dart with `#[dart(...)]` on itself, its fields and its variants.
//!
//! The derive adds nothing to the build: `native/meteor-dart-gen` reads the
//! attributes from the source, where it also finds the types without any.
//! `docs/ffi.md` lists what the attributes say.

use proc_macro::TokenStream;

#[proc_macro_derive(Dart, attributes(dart))]
pub fn derive_dart(_item: TokenStream) -> TokenStream {
    TokenStream::new()
}
