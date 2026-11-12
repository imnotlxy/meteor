//! A readable copy of an encrypted picture, for an image pack: packs name
//! media by its address alone, so whoever uses the pack could not decrypt
//! what a message brought. The copy is what goes back to the server, without
//! the metadata of the original and no larger than a sticker is shown.

use super::{
    Media, MessageImageFormat,
    image_metadata::clean_image,
    outgoing_image::{
        Decoded, JPEG_QUALITY, decode, displayed_size, encode, has_transparency, preparation_slot,
    },
};
use image::{GenericImageView, ImageFormat, imageops::FilterType, metadata::Orientation};
use meteor_dto::{ErrorCode, HubError};
use ruma::events::room::{EncryptedFile, MediaSource};
use std::sync::Arc;

/// The size other clients make their stickers, which shows sharp wherever a
/// sticker is shown.
const STICKER_LONG_SIDE: u32 = 512;

/// What to upload. The type and size are unknown for a picture that does not
/// decode here, which goes as it came.
#[derive(Debug)]
pub struct PackCopy {
    pub bytes: Vec<u8>,
    pub mime_type: Option<String>,
    pub dimensions: Option<(u32, u32)>,
}

impl Media {
    /// Stops with [`ErrorCode::TooLarge`] for a copy the server would not
    /// take, which only an animation can be: those keep their frames, so
    /// they stay the size they are.
    pub async fn pack_copy(&self, file: EncryptedFile) -> Result<PackCopy, HubError> {
        let original = MessageImageFormat {
            width: 0,
            height: 0,
            original: true,
            animated: false,
        };
        let source = MediaSource::Encrypted(Box::new(file));
        let picture = self.message_image(source, None, original, false).await?;
        let picture = picture
            .ok_or_else(|| HubError::new(ErrorCode::NotFound, "The image could not be fetched"))?;
        let copy = fitted_copy(picture).await;
        self.ensure_within_upload_limit(copy.bytes.len() as u64)
            .await?;
        Ok(copy)
    }
}

/// Works on a blocking thread like the images that are sent, and shares the
/// bytes with it so that a decoder that panics leaves them to go as they are.
async fn fitted_copy(picture: Vec<u8>) -> PackCopy {
    let _slot = preparation_slot().await;
    let picture = Arc::new(picture);
    let source = Arc::clone(&picture);
    let fitted = tokio::task::spawn_blocking(move || fit(&source))
        .await
        .ok()
        .flatten();
    let picture = Arc::try_unwrap(picture).unwrap_or_else(|picture| picture.as_ref().clone());
    match fitted {
        Some(fitted) => PackCopy {
            bytes: fitted.bytes.unwrap_or(picture),
            mime_type: Some(fitted.mime_type),
            dimensions: Some(fitted.dimensions),
        },
        None => PackCopy {
            bytes: picture,
            mime_type: None,
            dimensions: None,
        },
    }
}

struct Fitted {
    /// `None` when the picture goes as it came.
    bytes: Option<Vec<u8>>,
    mime_type: String,
    dimensions: (u32, u32),
}

/// `None` for what does not decode.
fn fit(picture: &[u8]) -> Option<Fitted> {
    let Decoded {
        format,
        pixels,
        orientation,
        icc_profile,
    } = decode(picture)?;
    let cleaned = clean_image(format, picture);
    let keeps_frames =
        format == ImageFormat::Gif || cleaned.as_ref().is_some_and(|image| image.is_animated);
    let exceeds_long_side = pixels.width().max(pixels.height()) > STICKER_LONG_SIDE;
    // Removing the metadata removes the orientation too, so a turned picture
    // is drawn anew the way it is shown.
    let stays = !exceeds_long_side && orientation == Orientation::NoTransforms && cleaned.is_some();
    if keeps_frames || stays {
        return Some(Fitted {
            bytes: cleaned.map(|image| image.bytes.into_owned()),
            mime_type: format.to_mime_type().to_owned(),
            dimensions: pixels.dimensions(),
        });
    }
    let displayed = displayed_size(pixels.dimensions(), orientation);
    let mut pixels = if exceeds_long_side {
        pixels.resize(STICKER_LONG_SIDE, STICKER_LONG_SIDE, FilterType::CatmullRom)
    } else {
        pixels
    };
    pixels.apply_orientation(orientation);
    let lossless = format == ImageFormat::Png || has_transparency(&pixels);
    let drawn = encode(&pixels, lossless, JPEG_QUALITY, icc_profile.as_deref());
    Some(match drawn {
        Some(image) => Fitted {
            bytes: Some(image.bytes),
            mime_type: image.mime_type.to_string(),
            dimensions: (image.width, image.height),
        },
        None => Fitted {
            bytes: None,
            mime_type: format.to_mime_type().to_owned(),
            dimensions: displayed,
        },
    })
}

#[cfg(test)]
#[path = "pack_copy_tests.rs"]
mod tests;
