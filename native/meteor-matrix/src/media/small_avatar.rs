//! Avatars at the size they are shown. A server asked for a thumbnail may
//! have none, or answer with the whole picture, and what someone made their
//! avatar may be a photo straight from a camera: how much may arrive is one
//! matter, and what is kept of it another. Whatever arrives is drawn anew at
//! one of a few sizes right away, so that only its download and that one
//! decode take the memory of the picture it was, and neither the cache nor
//! whoever shows it ever holds more than a small one.
//!
//! Animations stay as they came, frames and all: drawn anew they would be a
//! still of their first frame.

use super::{
    fetch::{Attempts, Copy, fetch_bytes_reserving},
    image_metadata::{clean_image, is_progressive_jpeg},
    images::{CopyLimit, ImageLimits},
    memory_budget::{image_memory, shrinking_memory},
    outgoing_image::{Decoded, declared_size, decode, encode, has_transparency, matching_profile},
    transfers::TransferError,
};
use image::{
    DynamicImage, ImageEncoder, ImageFormat, codecs::webp::WebPEncoder, imageops::FilterType,
};
use meteor_dto::TransferFailure;
use meteor_net::Net;
use ruma::MxcUri;

/// The sides avatars are kept at, in physical pixels: one request per size
/// a widget happens to have would keep as many copies of every avatar.
const SIDES: [u32; 4] = [64, 128, 256, 512];
/// A picture is shown filling a circle, so its shorter side is what has to
/// match. The longer one of a panorama is cut off here, rather than left as
/// long as its shape makes it.
const LONGEST_FOR_ITS_SIDE: u32 = 4;

/// What the share extension of iOS takes of a thumbnail. iOS ends an
/// extension's process once it holds a few tens of megabytes, of which the
/// rest of its work already takes a good part, so the picture and its pixels
/// have to fit in a few megabytes: these make 1 MiB of bytes and 4 MiB of
/// pixels.
const EXTENSION_THUMBNAIL: CopyLimit = CopyLimit {
    bytes: 1 << 20,
    pixels: 1024 * 1024,
};

/// A picture is held twice at most: finding out whether it is an animation
/// may copy it once without what else it carries, and the decoder of a JPEG
/// reads all of it into a copy of its own.
pub(super) const HELD_PER_BYTE: u64 = 2;

/// The side to keep a picture at that is shown `width` by `height` physical
/// pixels large: the smallest that is no smaller, or else the largest.
pub(super) fn side_for(width: u32, height: u32) -> u32 {
    let shown = width.max(height);
    let largest = SIDES[SIDES.len() - 1];
    SIDES
        .into_iter()
        .find(|side| *side >= shown)
        .unwrap_or(largest)
}

/// What a picture drawn anew is written as.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Encoding {
    /// For the app's own widgets: PNG or lossless WebP, whichever is smaller.
    Smallest,
    /// For the platforms' notifications and share sheets, not all of which
    /// read WebP.
    Png,
}

/// The size to draw a picture of `width` by `height` at for `side`, `None`
/// if it is no larger than that already.
fn smaller_size((width, height): (u32, u32), side: u32) -> Option<(u32, u32)> {
    let (shorter, longer) = (width.min(height), width.max(height));
    if shorter == 0 {
        return None;
    }
    let longest = side.saturating_mul(LONGEST_FOR_ITS_SIDE);
    let scale = (f64::from(side) / f64::from(shorter)).min(f64::from(longest) / f64::from(longer));
    if scale >= 1.0 {
        return None;
    }
    let scaled = |length: u32| ((f64::from(length) * scale).round() as u32).max(1);
    Some((scaled(width), scaled(height)))
}

/// A picture that is to be drawn anew at one of the sides. Small ones, the
/// animations, and what this app cannot decode are none.
pub(super) struct Smaller {
    side: u32,
    takes: u64,
}

impl Smaller {
    /// Read from the header of `picture` and, for the formats that can hold
    /// frames, from walking its parts; nothing of it is decoded.
    pub(super) fn of(picture: &[u8], side: u32) -> Option<Self> {
        let format = image::guess_format(picture).ok()?;
        let (dimensions, pixels) = declared_size(picture)?;
        smaller_size(dimensions, side)?;
        let may_hold_frames = matches!(
            format,
            ImageFormat::Gif | ImageFormat::Png | ImageFormat::WebP
        );
        // Unless it was read to its end, such a picture may be an animation.
        let keeps_frames = may_hold_frames
            && clean_image(format, picture).is_none_or(|cleaned| cleaned.is_animated);
        if keeps_frames {
            return None;
        }
        let takes = pixels.saturating_add(decoder_keeps(format, picture, dimensions, pixels));
        Some(Self { side, takes })
    }

    /// The memory drawing it takes.
    pub(super) fn takes(&self) -> u64 {
        self.takes
    }

    /// `picture` drawn anew, or as it came if it fails to decode.
    pub(super) fn drawn(&self, picture: Vec<u8>, encoding: Encoding) -> Vec<u8> {
        drawn_smaller(&picture, self.side, encoding).unwrap_or(picture)
    }
}

/// What the decoders hold beside the pixels they give out, at most. Only
/// the pixels of the others are whole pictures in memory.
fn decoder_keeps(
    format: ImageFormat,
    picture: &[u8],
    (width, height): (u32, u32),
    pixels: u64,
) -> u64 {
    match format {
        // Two bytes for every sample of every pass, until the last.
        ImageFormat::Jpeg if is_progressive_jpeg(picture) => pixels.saturating_mul(2),
        // Four bytes a pixel of a lossless one before it is given out with
        // or without its alpha, and less than that of a lossy one's planes.
        ImageFormat::WebP => u64::from(width) * u64::from(height) * 4,
        // A byte a pixel for where each one's color is in the palette.
        ImageFormat::Gif => u64::from(width) * u64::from(height),
        _ => 0,
    }
}

fn drawn_smaller(picture: &[u8], side: u32, encoding: Encoding) -> Option<Vec<u8>> {
    let Decoded {
        pixels,
        orientation,
        icc_profile,
        ..
    } = decode(picture)?;
    let (width, height) = smaller_size((pixels.width(), pixels.height()), side)?;
    crate::crypto::pause::at_while_blocking(DRAWING_A_PICTURE_SMALLER);
    // Averaging brings a photo many times too large near its size much
    // faster than the filter would, which then has little left to lose.
    let nearly = if pixels.width() / 2 >= width && pixels.height() / 2 >= height {
        pixels.thumbnail_exact(width * 2, height * 2)
    } else {
        pixels
    };
    let mut small = nearly.resize_exact(width, height, FilterType::Lanczos3);
    drop(nearly);
    small.apply_orientation(orientation);
    let small = if has_transparency(&small) {
        DynamicImage::ImageRgba8(small.to_rgba8())
    } else {
        DynamicImage::ImageRgb8(small.to_rgb8())
    };
    let icc_profile = icc_profile.as_deref();
    let png = encode(&small, true, u8::MAX, icc_profile).map(|png| png.bytes);
    match encoding {
        Encoding::Png => png,
        Encoding::Smallest => [png, webp(&small, icc_profile)]
            .into_iter()
            .flatten()
            .min_by_key(Vec::len),
    }
}

fn webp(image: &DynamicImage, icc_profile: Option<&[u8]>) -> Option<Vec<u8>> {
    let mut bytes = Vec::new();
    let mut encoder = WebPEncoder::new_lossless(&mut bytes);
    if let Some(profile) = matching_profile(image, icc_profile) {
        // Refused only by encoders that cannot embed one at all.
        let _ = encoder.set_icc_profile(profile.to_vec());
    }
    image.write_with_encoder(encoder).ok()?;
    Some(bytes)
}

/// How far to go for an avatar that shows outside the app's own widgets.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum AvatarReach {
    /// The server's thumbnail, and the whole picture from a server that has
    /// none, each within what the app's widgets take of them.
    Picture,
    /// Only a thumbnail of a few megabytes at most, see
    /// [`EXTENSION_THUMBNAIL`]. A server without thumbnails leaves the
    /// avatar out: the whole picture may be a photo whose pixels alone take
    /// more than iOS lets the process have.
    SmallThumbnail,
}

impl AvatarReach {
    /// For the processes beside the app: the share extension of iOS lives
    /// within tens of megabytes, while Android's notification process, the
    /// UnifiedPush helper and the share extension of macOS have the room the
    /// app has.
    pub(crate) fn beside_the_app() -> Self {
        if cfg!(target_os = "ios") {
            Self::SmallThumbnail
        } else {
            Self::Picture
        }
    }

    fn limits(self) -> (CopyLimit, Option<CopyLimit>) {
        match self {
            Self::Picture => {
                let limits = ImageLimits::default();
                (limits.thumbnail, Some(limits.original))
            }
            Self::SmallThumbnail => (EXTENSION_THUMBNAIL, None),
        }
    }
}

/// A PNG of the avatar at `uri`, `side` pixels on its shorter side, for
/// what shows outside the app, where a failure only means going without it.
pub(crate) async fn small_avatar(
    net: &Net,
    uri: &MxcUri,
    side: u32,
    reach: AvatarReach,
) -> Option<Vec<u8>> {
    fetched_small(net, uri, side, reach, Attempts::WaitingOutRateLimits)
        .await
        .ok()
}

/// Like [`small_avatar`] with one attempt at each copy, for what does
/// without it until its next chance: a rate limit, a lost connection, and an
/// attempt that the client's limit for one attempt ends all fail it, with
/// what went wrong.
pub(crate) async fn small_avatar_once(
    net: &Net,
    uri: &MxcUri,
    side: u32,
) -> Result<Vec<u8>, String> {
    fetched_small(net, uri, side, AvatarReach::Picture, Attempts::One)
        .await
        .map_err(|error| error.message)
}

async fn fetched_small(
    net: &Net,
    uri: &MxcUri,
    side: u32,
    reach: AvatarReach,
    attempts: Attempts,
) -> Result<Vec<u8>, TransferError> {
    let (thumbnail_limit, file_limit) = reach.limits();
    let thumbnail = Copy::Thumbnail {
        width: side,
        height: side,
        animated: false,
    };
    let within = async |copy: Copy, limit: CopyLimit| {
        let (bytes, reservation) = fetch_bytes_reserving(
            net,
            uri,
            copy,
            limit.bytes,
            image_memory(),
            HELD_PER_BYTE,
            attempts,
        )
        .await?;
        if !limit.admits(&bytes) {
            return Err(too_many_pixels());
        }
        Ok((bytes, reservation))
    };
    let (picture, reservation) = match (within(thumbnail, thumbnail_limit).await, file_limit) {
        (Ok(fetched), _) => fetched,
        (Err(_), Some(limit)) => within(Copy::File, limit).await?,
        (Err(error), None) => return Err(error),
    };
    crate::crypto::pause::at(HOLDING_A_FETCHED_AVATAR).await;
    let (picture, smaller) = blocking(move || {
        let smaller = Smaller::of(&picture, side);
        (picture, smaller)
    })
    .await?;
    let Some(smaller) = smaller else {
        return Ok(picture);
    };
    // Waited for with the bytes still counted: nothing that holds a share
    // of this budget waits for one of the other.
    let pixels = shrinking_memory()
        .reserve_whole(smaller.takes())
        .await
        .ok_or_else(too_many_pixels)?;
    blocking(move || {
        let _held = (reservation, pixels);
        smaller.drawn(picture, Encoding::Png)
    })
    .await
}

async fn blocking<T: Send + 'static>(
    work: impl FnOnce() -> T + Send + 'static,
) -> Result<T, TransferError> {
    tokio::task::spawn_blocking(work)
        .await
        .map_err(|error| TransferError::new(TransferFailure::Unknown, error.to_string()))
}

fn too_many_pixels() -> TransferError {
    TransferError::new(TransferFailure::TooLarge, "The picture has too many pixels")
}

/// Where a test finds a fetched avatar still holding its share of memory.
pub(super) const HOLDING_A_FETCHED_AVATAR: &str = "media.avatar.fetched";
/// Where a test finds a picture decoded and about to be drawn smaller.
pub(super) const DRAWING_A_PICTURE_SMALLER: &str = "media.picture.drawing";

#[cfg(test)]
#[path = "small_avatar_tests.rs"]
mod tests;
