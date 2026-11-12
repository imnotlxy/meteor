//! A readable copy of an encrypted picture, for an image pack: packs name
//! media by its address alone, so whoever uses the pack could not decrypt
//! what a message brought. The copy is what goes back to the server, without
//! the metadata of the original and no larger than a sticker is shown.
//!
//! The copy goes out unencrypted, so a picture whose metadata cannot be
//! vouched for gone is refused rather than sent as it came, and the
//! decrypted original stays in memory, out of the image cache.

use super::{
    Media,
    fetch::{Copy, decrypt_bytes, fetch_bytes_within},
    image_metadata::{CleanedImage, clean_image},
    outgoing_image::{
        Decoded, JPEG_QUALITY, MAX_IMAGE_INPUT_BYTES, decode, encode, has_transparency,
        metadata_not_removable, preparation_slot,
    },
};
use image::{GenericImageView, ImageFormat, imageops::FilterType, metadata::Orientation};
use meteor_dto::HubError;
use ruma::events::room::EncryptedFile;
use std::borrow::Cow;

/// The size other clients make their stickers, which shows sharp wherever a
/// sticker is shown.
const STICKER_LONG_SIDE: u32 = 512;

/// What to upload.
#[derive(Debug)]
pub struct PackCopy {
    pub bytes: Vec<u8>,
    pub mime_type: String,
    pub dimensions: (u32, u32),
}

impl Media {
    /// Stops with [`meteor_dto::ErrorCode::TooLarge`] for an original larger
    /// than what an image that is sent may be, and for a copy the server
    /// would not take, which only an animation can be: those keep their
    /// frames, so they stay the size they are. Stops with
    /// [`meteor_dto::ErrorCode::MetadataNotRemovable`] for a picture that
    /// cannot be told free of its metadata.
    pub async fn pack_copy(&self, file: EncryptedFile) -> Result<PackCopy, HubError> {
        self.pack_copy_within(file, MAX_IMAGE_INPUT_BYTES).await
    }

    async fn pack_copy_within(
        &self,
        file: EncryptedFile,
        limit: u64,
    ) -> Result<PackCopy, HubError> {
        // Taken before the download, so that pictures added together wait
        // with their bytes still on the server.
        let _slot = preparation_slot().await;
        let ciphertext = fetch_bytes_within(&self.inner.net, &file.url, Copy::File, limit).await?;
        let copied = tokio::task::spawn_blocking(move || {
            let picture = decrypt_bytes(&ciphertext, file.into())?;
            drop(ciphertext);
            fit(picture)
        });
        let copy = copied.await.map_err(|_| metadata_not_removable())??;
        self.ensure_within_upload_limit(copy.bytes.len() as u64)
            .await?;
        Ok(copy)
    }
}

fn fit(picture: Vec<u8>) -> Result<PackCopy, HubError> {
    let Decoded {
        format,
        pixels,
        orientation,
        icc_profile,
    } = decode(&picture).ok_or_else(metadata_not_removable)?;
    let cleaned = clean_image(format, &picture);
    let may_hold_frames = matches!(
        format,
        ImageFormat::Gif | ImageFormat::Png | ImageFormat::WebP
    );
    // Unless it was read to its end, such a picture may be an animation,
    // which drawing it anew would leave a still of its first frame.
    let cleaned = match cleaned {
        None if may_hold_frames => return Err(metadata_not_removable()),
        cleaned => cleaned.map(|CleanedImage { bytes, is_animated }| {
            let bytes = match bytes {
                Cow::Owned(bytes) => Some(bytes),
                Cow::Borrowed(_) => None,
            };
            (bytes, is_animated)
        }),
    };
    let keeps_frames =
        format == ImageFormat::Gif || cleaned.as_ref().is_some_and(|(_, animated)| *animated);
    let exceeds_long_side = pixels.width().max(pixels.height()) > STICKER_LONG_SIDE;
    // Removing the metadata removes the orientation too, so a turned picture
    // is drawn anew the way it is shown.
    let stays = !exceeds_long_side && orientation == Orientation::NoTransforms;
    if let Some((cleaned, _)) = cleaned
        && (keeps_frames || stays)
    {
        return Ok(PackCopy {
            bytes: cleaned.unwrap_or(picture),
            mime_type: format.to_mime_type().to_owned(),
            dimensions: pixels.dimensions(),
        });
    }
    let mut pixels = if exceeds_long_side {
        pixels.resize(STICKER_LONG_SIDE, STICKER_LONG_SIDE, FilterType::CatmullRom)
    } else {
        pixels
    };
    pixels.apply_orientation(orientation);
    let lossless = format == ImageFormat::Png || has_transparency(&pixels);
    let drawn = encode(&pixels, lossless, JPEG_QUALITY, icc_profile.as_deref())
        .ok_or_else(metadata_not_removable)?;
    Ok(PackCopy {
        bytes: drawn.bytes,
        mime_type: drawn.mime_type.to_string(),
        dimensions: (drawn.width, drawn.height),
    })
}

#[cfg(test)]
#[path = "pack_copy_tests.rs"]
mod tests;
