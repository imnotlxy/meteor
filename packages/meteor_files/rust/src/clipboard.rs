//! What the platform implementations take and tell, in the terms of the Dart
//! side.

/// An image to copy: the PNG every app can paste, and the bytes it was sent
/// as, which apps that know the format get unchanged.
pub struct ImageToCopy {
    pub png: Vec<u8>,
    pub original: Vec<u8>,
    pub original_mime_type: Option<String>,
}

#[derive(Debug, PartialEq, Eq)]
pub enum Copied {
    Done,
    /// Another app held the clipboard, which only Windows lets one do.
    #[cfg(windows)]
    Busy,
    Failed,
}

/// Why an image on the clipboard could not be taken; none of the formats it
/// was offered in gave a usable image.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ImageError {
    /// The source app sent no data.
    Unreadable,
    /// The data is not a valid image.
    Undecodable,
    /// The image could not be converted to PNG.
    Unencodable,
}

#[derive(Debug, PartialEq, Eq)]
pub enum Paste {
    /// Nothing to attach; the paste inserts text.
    Nothing,
    Files(Vec<String>),
    Image {
        bytes: Vec<u8>,
        mime_type: &'static str,
    },
    ImageError(ImageError),
}

impl ImageError {
    pub fn name(self) -> &'static str {
        match self {
            Self::Unreadable => "unreadable",
            Self::Undecodable => "undecodable",
            Self::Unencodable => "unencodable",
        }
    }
}
