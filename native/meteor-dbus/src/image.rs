//! The picture of a notification, as `org.freedesktop.Notifications` takes
//! it: rows of straight RGBA.

use std::path::Path;
use zbus::Variant;

/// The size the pictures of notifications are shown at, which the files Rust
/// keeps of avatars already have.
const ICON_SIZE: u32 = 96;
const BITS_PER_SAMPLE: i32 = 8;
const CHANNELS: i32 = 4;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Image {
    pub width: i32,
    pub height: i32,
    pub rgba: Vec<u8>,
}

impl Image {
    /// The picture in the PNG file at `path`, as `notify/avatar.rs` of
    /// `meteor-matrix` keeps them; `None` for a file that is gone or holds no
    /// picture, without which the notification goes.
    pub fn from_png_file(path: &Path) -> Option<Self> {
        let bytes = std::fs::read(path).ok()?;
        Self::from_png(&bytes)
    }

    pub fn from_png(bytes: &[u8]) -> Option<Self> {
        if bytes.is_empty() {
            return None;
        }
        let decoded = image::load_from_memory_with_format(bytes, image::ImageFormat::Png).ok()?;
        let sized = if decoded.width() == ICON_SIZE && decoded.height() == ICON_SIZE {
            decoded
        } else {
            decoded.resize_exact(ICON_SIZE, ICON_SIZE, image::imageops::FilterType::Triangle)
        };
        let rgba = sized.into_rgba8();
        Some(Self {
            width: i32::try_from(rgba.width()).ok()?,
            height: i32::try_from(rgba.height()).ok()?,
            rgba: rgba.into_raw(),
        })
    }

    /// The `image-data` hint: `(iiibiiay)`.
    pub(crate) fn hint(&self) -> Variant<'static> {
        Variant::from((
            self.width,
            self.height,
            self.width * CHANNELS,
            true,
            BITS_PER_SAMPLE,
            CHANNELS,
            self.rgba.clone(),
        ))
    }
}
