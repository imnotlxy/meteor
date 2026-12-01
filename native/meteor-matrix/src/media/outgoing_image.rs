//! Prepares an image for sending: one decode yields the compressed copy, the
//! thumbnail that spares receivers the full download, and the blurhash. An
//! image that stays as it is still loses its metadata, see [`clean_image`].
//!
//! This runs in Rust rather than in a Dart isolate because the bytes already
//! end up here, so nothing is copied across the FFI boundary, and because the
//! blurhash needs the same decoded pixels.

use super::{
    blurhash::image_blurhash,
    image_metadata::{CleanedImage, clean_image},
};
use crate::error::OpError;
use image::{
    DynamicImage, GenericImageView, ImageDecoder, ImageEncoder, ImageError, ImageFormat,
    ImageReader, ImageResult, Limits,
    codecs::{
        jpeg::JpegEncoder,
        png::{CompressionType, FilterType as PngFilter, PngEncoder},
    },
    imageops::FilterType,
    metadata::Orientation,
};
use meteor_dto::ErrorCode;
use std::{borrow::Cow, io::Cursor, sync::Arc};
use tokio::sync::{Semaphore, SemaphorePermit};

/// The largest long side that gets sent, matching what Telegram sends.
const MAX_LONG_SIDE: u32 = 2560;
/// Below this an image in bounds is left alone: re-encoding would cost
/// quality and save little.
const ALREADY_SMALL_BYTES: usize = 1 << 20;
pub(super) const JPEG_QUALITY: u8 = 87;
/// Large enough for a timeline bubble on a high density screen, and the size
/// Element's thumbnails have.
const THUMBNAIL_LONG_SIDE: u32 = 800;
const THUMBNAIL_JPEG_QUALITY: u8 = 75;

/// What a decode may take: a 108 megapixel phone photo fits, and a file of a
/// few bytes declaring a gigantic image does not get to ask for gigabytes.
/// Pixels are limited on their own because gray ones triple on the way to RGB.
pub(crate) const MAX_DECODED_PIXELS: u64 = 140_000_000;
const MAX_DECODED_BYTES: u64 = 420 << 20;
const SENDING: DecodeBudget = DecodeBudget {
    pixels: MAX_DECODED_PIXELS,
    bytes: MAX_DECODED_BYTES,
};
/// The largest file that gets read to be processed, which is what bounds the
/// memory an image can take before its pixels are looked at. Far above what
/// cameras write. `maxProcessableImageBytes` in Dart keeps previews below it.
pub(crate) const MAX_IMAGE_INPUT_BYTES: u64 = 256 << 20;
/// Enough to tell any format [`image::guess_format`] knows.
pub(crate) const IMAGE_SIGNATURE_LENGTH: u64 = 32;
/// Decoded camera photos take hundreds of megabytes each, so a batch of them
/// waits here rather than all being in memory at once.
static PREPARATION_SLOTS: Semaphore = Semaphore::const_new(2);

/// Whether `head`, the start of a file, is that of an image format at all.
pub(crate) fn starts_like_an_image(head: &[u8]) -> bool {
    image::guess_format(head).is_ok()
}

/// To hold from before an image is read until it is prepared. `None` only if
/// the slots were closed, which nothing does.
pub(crate) async fn preparation_slot() -> Option<SemaphorePermit<'static>> {
    PREPARATION_SLOTS.acquire().await.ok()
}

/// An image encoded by [`prepare_outgoing_image`].
#[derive(Debug)]
pub(crate) struct EncodedImage {
    pub(crate) bytes: Vec<u8>,
    pub(crate) mime_type: mime::Mime,
    pub(crate) width: u32,
    pub(crate) height: u32,
}

/// What goes out for an image. Everything but `bytes` stays empty for an
/// original that cannot be decoded.
#[derive(Debug)]
pub(crate) struct OutgoingImage {
    pub(crate) bytes: Vec<u8>,
    /// The new type, when `bytes` are in another format than what came in.
    pub(crate) reencoded_as: Option<mime::Mime>,
    /// As displayed, so after applying the orientation.
    pub(crate) dimensions: Option<(u32, u32)>,
    pub(crate) blurhash: Option<String>,
    pub(crate) is_animated: Option<bool>,
    pub(crate) thumbnail: Option<EncodedImage>,
}

impl OutgoingImage {
    /// An original nothing could be learned from.
    pub(crate) fn untouched(bytes: Vec<u8>) -> Self {
        Self {
            bytes,
            reencoded_as: None,
            dimensions: None,
            blurhash: None,
            is_animated: None,
            thumbnail: None,
        }
    }
}

pub(crate) fn metadata_not_removable() -> OpError {
    OpError::new(
        ErrorCode::MetadataNotRemovable,
        "Could not remove the metadata of this image",
    )
}

/// Works on a blocking thread, since a camera photo takes long enough to
/// stall the async executor. The bytes are shared with that thread so a panic
/// in a decoder still leaves them to send.
///
/// Unless `send_original` is set, this never hands back metadata: an image it
/// cannot vouch for is refused with [`ErrorCode::MetadataNotRemovable`], which
/// leaves the decision to the user.
pub(crate) async fn prepare_outgoing_image(
    bytes: Vec<u8>,
    send_original: bool,
) -> Result<OutgoingImage, OpError> {
    let bytes = Arc::new(bytes);
    let source = Arc::clone(&bytes);
    let prepared = tokio::task::spawn_blocking(move || prepare(&source, send_original))
        .await
        .ok()
        .flatten();
    let bytes = Arc::try_unwrap(bytes).unwrap_or_else(|bytes| bytes.as_ref().clone());
    match prepared {
        Some(prepared) => Ok(prepared.into_outgoing(bytes)),
        None if send_original => Ok(OutgoingImage::untouched(bytes)),
        None => Err(metadata_not_removable()),
    }
}

/// What one decode may take.
#[derive(Clone, Copy, Debug)]
pub(crate) struct DecodeBudget {
    pub(crate) pixels: u64,
    pub(crate) bytes: u64,
}

/// Whether `bytes` decode as an image within `budget`.
pub(crate) fn decodes_within(bytes: &[u8], budget: DecodeBudget) -> bool {
    decoder_within_budget(bytes, budget)
        .and_then(|(_, decoder)| DynamicImage::from_decoder(decoder).ok())
        .is_some()
}

/// What reading an image's header may allocate. The PNG decoder inflates
/// what precedes the pixels, a colour profile among it, to find the
/// dimensions, and a few bytes can inflate to as much as it is allowed.
const HEADER_MAX_BYTES: u64 = 4 << 20;

/// What decoding `bytes` would take, read from their header alone; `None`
/// for what is not an image this app decodes, or more than `budget`.
pub(crate) fn decoded_size(bytes: &[u8], budget: DecodeBudget) -> Option<u64> {
    let (dimensions, size) = declared_size(bytes)?;
    fits_memory_budget(dimensions, size, budget).then_some(size)
}

/// The width and height `bytes` say they have and what decoding them would
/// take, read from their header alone; `None` for what is not an image this
/// app decodes.
pub(super) fn declared_size(bytes: &[u8]) -> Option<((u32, u32), u64)> {
    let (_, decoder) = decoder_allocating(bytes, HEADER_MAX_BYTES).ok()?;
    Some((decoder.dimensions(), decoder.total_bytes()))
}

/// Whether the image in `bytes` says it has no more than `max_pixels`, read
/// from its header alone. What this app cannot read passes: whoever shows it
/// decodes it on its own terms, or fails to. A header that takes more memory
/// to read than one may does not.
pub(crate) fn declares_at_most(bytes: &[u8], max_pixels: u64) -> bool {
    match decoder_allocating(bytes, HEADER_MAX_BYTES) {
        Ok((_, decoder)) => {
            let (width, height) = decoder.dimensions();
            u64::from(width) * u64::from(height) <= max_pixels
        }
        Err(ImageError::Limits(_)) => false,
        Err(_) => true,
    }
}

enum Output {
    Source,
    Cleaned(Vec<u8>),
    Reencoded(EncodedImage),
}

impl Output {
    fn cleaned(cleaned: CleanedImage<'_>) -> Self {
        match cleaned.bytes {
            Cow::Borrowed(_) => Self::Source,
            Cow::Owned(bytes) => Self::Cleaned(bytes),
        }
    }
}

struct Prepared {
    output: Output,
    dimensions: (u32, u32),
    blurhash: Option<String>,
    is_animated: bool,
    thumbnail: Option<EncodedImage>,
}

impl Prepared {
    fn into_outgoing(self, original: Vec<u8>) -> OutgoingImage {
        let (bytes, reencoded_as) = match self.output {
            Output::Source => (original, None),
            Output::Cleaned(bytes) => (bytes, None),
            Output::Reencoded(image) => (image.bytes, Some(image.mime_type)),
        };
        OutgoingImage {
            bytes,
            reencoded_as,
            dimensions: Some(self.dimensions),
            blurhash: self.blurhash,
            is_animated: Some(self.is_animated),
            thumbnail: self.thumbnail,
        }
    }
}

pub(super) struct Decoded {
    pub(super) format: ImageFormat,
    pub(super) pixels: DynamicImage,
    pub(super) orientation: Orientation,
    pub(super) icc_profile: Option<Vec<u8>>,
}

pub(super) fn decode(bytes: &[u8]) -> Option<Decoded> {
    let (format, mut decoder) = decoder_within_budget(bytes, SENDING)?;
    let orientation = decoder.orientation().unwrap_or(Orientation::NoTransforms);
    let icc_profile = decoder.icc_profile().ok().flatten();
    Some(Decoded {
        format,
        pixels: DynamicImage::from_decoder(decoder).ok()?,
        orientation,
        icc_profile,
    })
}

/// `from_decoder` allocates what a file declares without asking the limits,
/// so the check here is what stands between such a file and the allocation.
fn decoder_within_budget(
    bytes: &[u8],
    budget: DecodeBudget,
) -> Option<(ImageFormat, impl ImageDecoder + '_)> {
    let (format, decoder) = decoder_allocating(bytes, budget.bytes).ok()?;
    fits_memory_budget(decoder.dimensions(), decoder.total_bytes(), budget)
        .then_some((format, decoder))
}

fn decoder_allocating(
    bytes: &[u8],
    max_alloc: u64,
) -> ImageResult<(ImageFormat, impl ImageDecoder + '_)> {
    let format = image::guess_format(bytes)?;
    let mut reader = ImageReader::with_format(Cursor::new(bytes), format);
    let mut limits = Limits::default();
    limits.max_alloc = Some(max_alloc);
    reader.limits(limits);
    Ok((format, reader.into_decoder()?))
}

fn fits_memory_budget((width, height): (u32, u32), total_bytes: u64, budget: DecodeBudget) -> bool {
    u64::from(width)
        .checked_mul(u64::from(height))
        .is_some_and(|pixels| pixels <= budget.pixels)
        && total_bytes <= budget.bytes
}

/// `None` when the image cannot be decoded, or, unless `send_original` is set,
/// when no copy without its metadata can be made.
fn prepare(bytes: &[u8], send_original: bool) -> Option<Prepared> {
    let Decoded {
        format,
        pixels: decoded,
        orientation,
        icc_profile,
    } = decode(bytes)?;
    let cleaned = clean_image(format, bytes);
    let is_animated = cleaned.as_ref().is_some_and(|image| image.is_animated);
    let may_hold_frames = matches!(
        format,
        ImageFormat::Gif | ImageFormat::Png | ImageFormat::WebP
    );
    if cleaned.is_none() && may_hold_frames && !send_original {
        return None;
    }
    let keeps_frames = is_animated || format == ImageFormat::Gif;
    // What said how to turn an animation goes with its metadata.
    let orientation = if is_animated && !send_original {
        Orientation::NoTransforms
    } else {
        orientation
    };

    let exceeds_long_side = decoded.width().max(decoded.height()) > MAX_LONG_SIDE;
    let is_heavy = exceeds_long_side || bytes.len() > ALREADY_SMALL_BYTES;
    let displayed_size = displayed_size(decoded.dimensions(), orientation);
    let mut pixels = if exceeds_long_side {
        decoded.resize(MAX_LONG_SIDE, MAX_LONG_SIDE, FilterType::CatmullRom)
    } else {
        decoded
    };
    // After scaling, so that a large photo is not turned around at full size.
    pixels.apply_orientation(orientation);

    let output = if send_original {
        Output::Source
    } else if keeps_frames {
        Output::cleaned(cleaned?)
    } else {
        let has_metadata = !matches!(
            cleaned,
            Some(CleanedImage {
                bytes: Cow::Borrowed(_),
                ..
            })
        );
        // Removing the metadata removes the orientation too.
        let must_reencode = exceeds_long_side
            || cleaned.is_none()
            || (has_metadata && orientation != Orientation::NoTransforms);
        let reencoded = (must_reencode || is_heavy)
            .then(|| {
                let lossless =
                    has_transparency(&pixels) || (format == ImageFormat::Png && !is_heavy);
                encode(&pixels, lossless, JPEG_QUALITY, icc_profile.as_deref())
            })
            .flatten();
        let cleaned_size = cleaned
            .as_ref()
            .map_or(bytes.len(), |image| image.bytes.len());
        match (reencoded, cleaned) {
            (Some(image), _) if must_reencode || image.bytes.len() < cleaned_size => {
                Output::Reencoded(image)
            }
            (_, Some(cleaned)) if !must_reencode => Output::cleaned(cleaned),
            _ => return None,
        }
    };

    let thumbnail_source = (pixels.width().max(pixels.height()) > THUMBNAIL_LONG_SIDE)
        .then(|| pixels.thumbnail(THUMBNAIL_LONG_SIDE, THUMBNAIL_LONG_SIDE));
    let (sent_size, dimensions) = match &output {
        Output::Source => (bytes.len(), displayed_size),
        Output::Cleaned(cleaned) => (cleaned.len(), displayed_size),
        Output::Reencoded(image) => (image.bytes.len(), pixels.dimensions()),
    };
    let thumbnail = thumbnail_source
        .as_ref()
        .and_then(|thumbnail| {
            let lossless = has_transparency(thumbnail);
            encode(
                thumbnail,
                lossless,
                THUMBNAIL_JPEG_QUALITY,
                icc_profile.as_deref(),
            )
        })
        .filter(|thumbnail| thumbnail.bytes.len() < sent_size);

    Some(Prepared {
        output,
        dimensions,
        blurhash: image_blurhash(thumbnail_source.as_ref().unwrap_or(&pixels)),
        is_animated,
        thumbnail,
    })
}

pub(super) fn displayed_size((width, height): (u32, u32), orientation: Orientation) -> (u32, u32) {
    match orientation {
        Orientation::Rotate90
        | Orientation::Rotate270
        | Orientation::Rotate90FlipH
        | Orientation::Rotate270FlipH => (height, width),
        _ => (width, height),
    }
}

pub(super) fn has_transparency(image: &DynamicImage) -> bool {
    image.color().has_alpha() && image.to_rgba8().pixels().any(|pixel| pixel.0[3] < u8::MAX)
}

/// A profile only means something for pixels of its colour space: decoding
/// turns CMYK into RGB, and read as RGB a CMYK profile would ruin the colours.
/// The space sits at a fixed place in the profile's header.
pub(super) fn matching_profile<'a>(
    image: &DynamicImage,
    icc_profile: Option<&'a [u8]>,
) -> Option<&'a [u8]> {
    const COLOUR_SPACE_RANGE: std::ops::Range<usize> = 16..20;
    icc_profile.filter(|profile| {
        image.color().has_color() && profile.get(COLOUR_SPACE_RANGE) == Some(b"RGB ".as_slice())
    })
}

/// The colour profile goes along, or a wide gamut photo would look washed
/// out. Nothing else of the source does: encoders only write what they are
/// given, which is what removes GPS positions and the like.
pub(super) fn encode(
    image: &DynamicImage,
    lossless: bool,
    jpeg_quality: u8,
    icc_profile: Option<&[u8]>,
) -> Option<EncodedImage> {
    let icc_profile = matching_profile(image, icc_profile);
    let mut bytes = Vec::new();
    let mime_type = if lossless {
        let mut encoder =
            PngEncoder::new_with_quality(&mut bytes, CompressionType::Default, PngFilter::Adaptive);
        if let Some(profile) = icc_profile {
            // Refused only by encoders that cannot embed one at all.
            let _ = encoder.set_icc_profile(profile.to_vec());
        }
        image.write_with_encoder(encoder).ok()?;
        mime::IMAGE_PNG
    } else {
        let mut encoder = JpegEncoder::new_with_quality(&mut bytes, jpeg_quality);
        if let Some(profile) = icc_profile {
            let _ = encoder.set_icc_profile(profile.to_vec());
        }
        DynamicImage::ImageRgb8(image.to_rgb8())
            .write_with_encoder(encoder)
            .ok()?;
        mime::IMAGE_JPEG
    };
    Some(EncodedImage {
        bytes,
        mime_type,
        width: image.width(),
        height: image.height(),
    })
}

/// `file_name` with the extension of `mime_type`, for an image that changed
/// format on the way out.
pub(crate) fn file_name_for(file_name: &str, mime_type: &mime::Mime) -> String {
    let extension = if *mime_type == mime::IMAGE_PNG {
        "png"
    } else {
        "jpg"
    };
    let stem = match file_name.rsplit_once('.') {
        Some((stem, _)) if !stem.is_empty() => stem,
        _ => file_name,
    };
    format!("{stem}.{extension}")
}

#[cfg(test)]
mod tests {
    use super::{
        ALREADY_SMALL_BYTES, MAX_DECODED_BYTES, MAX_LONG_SIDE, OutgoingImage, SENDING,
        THUMBNAIL_LONG_SIDE, declares_at_most, decoder_within_budget, file_name_for,
        fits_memory_budget, prepare_outgoing_image as prepare,
    };
    use image::{
        DynamicImage, GenericImageView, ImageFormat, Rgb, RgbImage, Rgba, RgbaImage,
        codecs::{gif::GifEncoder, jpeg::JpegEncoder},
    };
    use meteor_dto::ErrorCode;

    async fn prepare_outgoing_image(bytes: Vec<u8>, send_original: bool) -> OutgoingImage {
        match prepare(bytes, send_original).await {
            Ok(image) => image,
            Err(error) => unreachable!("preparing failed: {error:?}"),
        }
    }

    /// A few kilobytes that say they hold a colour profile of `profile_bytes`.
    #[cfg(target_os = "linux")]
    fn png_with_profile(profile_bytes: usize) -> Vec<u8> {
        use image::{ExtendedColorType, ImageEncoder, codecs::png::PngEncoder};
        let mut bytes = Vec::new();
        let mut encoder = PngEncoder::new(&mut bytes);
        let profiled = encoder.set_icc_profile(vec![0; profile_bytes]);
        assert!(profiled.is_ok());
        let written = encoder.write_image(&[0; 12], 2, 2, ExtendedColorType::Rgb8);
        assert!(written.is_ok(), "{written:?}");
        bytes
    }

    /// The decoder drops a profile it may not inflate and still tells the
    /// dimensions, so what is left to see is that it stopped inflating.
    #[cfg(target_os = "linux")]
    #[test]
    fn a_header_inflates_no_further_than_it_may() {
        use super::{HEADER_MAX_BYTES, decoded_size};
        use crate::media::heap_peak::{peak_growth, start_measuring};
        let bomb = png_with_profile(12 * HEADER_MAX_BYTES as usize);
        assert!(bomb.len() < 128 << 10, "{}", bomb.len());

        let start = start_measuring();
        let passes = declares_at_most(&bomb, 4);
        let size = decoded_size(&bomb, SENDING);
        let added = peak_growth(start);

        assert!(passes);
        assert_eq!(size, Some(12));
        assert!(
            added < 2 * HEADER_MAX_BYTES as usize,
            "the heap grew by {added} bytes"
        );
    }

    #[test]
    fn every_format_shown_tells_its_pixels_from_its_header() {
        let picture = DynamicImage::ImageRgb8(photo(1200, 900));
        for format in [
            ImageFormat::Png,
            ImageFormat::Jpeg,
            ImageFormat::Gif,
            ImageFormat::WebP,
            ImageFormat::Bmp,
        ] {
            let mut bytes = std::io::Cursor::new(Vec::new());
            let written = picture.write_to(&mut bytes, format);
            assert!(written.is_ok(), "{format:?}: {written:?}");
            let bytes = bytes.into_inner();
            assert!(declares_at_most(&bytes, 1200 * 900), "{format:?}");
            assert!(!declares_at_most(&bytes, 1200 * 900 - 1), "{format:?}");
        }
        assert!(declares_at_most(b"not an image", 0));
    }

    async fn is_refused(bytes: Vec<u8>) -> bool {
        matches!(
            prepare(bytes, false).await,
            Err(error) if error.code == ErrorCode::MetadataNotRemovable
        )
    }

    /// Stands in for a GPS position in an EXIF block.
    const GPS_MARKER: &[u8] = b"GPSLatitude=31.2304";

    /// Noise, so that the encoders cannot shrink it to nothing.
    fn photo(width: u32, height: u32) -> RgbImage {
        RgbImage::from_fn(width, height, |x, y| {
            let noise = x.wrapping_mul(2_654_435_761) ^ y.wrapping_mul(40_503);
            let noise = noise.wrapping_mul(2_246_822_519).to_be_bytes();
            Rgb([noise[0], noise[1], noise[2]])
        })
    }

    /// Red on the left half, to tell which way an image was turned.
    fn half_red(width: u32, height: u32) -> RgbImage {
        RgbImage::from_fn(width, height, |x, _| {
            if x < width / 2 {
                Rgb([220, 30, 30])
            } else {
                Rgb([30, 30, 220])
            }
        })
    }

    fn encoded(image: impl Into<DynamicImage>, format: ImageFormat) -> Vec<u8> {
        let mut bytes = std::io::Cursor::new(Vec::new());
        image
            .into()
            .write_to(&mut bytes, format)
            .unwrap_or_else(|error| unreachable!("in-memory encoding failed: {error}"));
        bytes.into_inner()
    }

    fn jpeg(image: &RgbImage) -> Vec<u8> {
        let mut bytes = Vec::new();
        JpegEncoder::new_with_quality(&mut bytes, 95)
            .encode_image(image)
            .unwrap_or_else(|error| unreachable!("in-memory encoding failed: {error}"));
        bytes
    }

    /// Puts a segment right behind the start of image marker.
    fn with_jpeg_segment(jpeg: &[u8], marker: u8, payload: &[u8]) -> Vec<u8> {
        let length = u16::try_from(payload.len() + 2)
            .unwrap_or_else(|_| unreachable!("the segment is short"));
        let mut bytes = jpeg[..2].to_vec();
        bytes.extend([0xFF, marker]);
        bytes.extend(length.to_be_bytes());
        bytes.extend(payload);
        bytes.extend(&jpeg[2..]);
        bytes
    }

    /// An EXIF block with `orientation` and, behind the IFD, `GPS_MARKER`.
    fn exif_segment(orientation: u16) -> Vec<u8> {
        let mut exif = b"Exif\0\0II*\0\x08\0\0\0\x01\0\x12\x01\x03\0\x01\0\0\0".to_vec();
        exif.extend(orientation.to_le_bytes());
        exif.extend([0, 0, 0, 0, 0, 0]);
        exif.extend(GPS_MARKER);
        exif
    }

    fn with_png_chunk(png: &[u8], kind: &[u8; 4], payload: &[u8]) -> Vec<u8> {
        const SIGNATURE_AND_HEADER: usize = 8 + 25;
        let length =
            u32::try_from(payload.len()).unwrap_or_else(|_| unreachable!("the chunk is short"));
        let mut bytes = png[..SIGNATURE_AND_HEADER].to_vec();
        bytes.extend(length.to_be_bytes());
        bytes.extend(kind);
        bytes.extend(payload);
        bytes.extend(crc32(kind, payload).to_be_bytes());
        bytes.extend(&png[SIGNATURE_AND_HEADER..]);
        bytes
    }

    fn crc32(kind: &[u8], payload: &[u8]) -> u32 {
        !kind.iter().chain(payload).fold(u32::MAX, |crc, byte| {
            (0..8).fold(crc ^ u32::from(*byte), |crc, _| {
                (crc >> 1) ^ (0xEDB8_8320 & (crc & 1).wrapping_neg())
            })
        })
    }

    fn contains(haystack: &[u8], needle: &[u8]) -> bool {
        haystack
            .windows(needle.len())
            .any(|window| window == needle)
    }

    fn decoded(bytes: &[u8]) -> DynamicImage {
        image::load_from_memory(bytes)
            .unwrap_or_else(|error| unreachable!("the output should decode: {error}"))
    }

    #[tokio::test(crate = "crate::testing::scoped")]
    async fn a_large_photo_is_scaled_down_with_a_thumbnail() {
        let image = prepare_outgoing_image(jpeg(&photo(3000, 1500)), false).await;

        assert_eq!(image.reencoded_as, Some(mime::IMAGE_JPEG));
        assert_eq!(image.dimensions, Some((MAX_LONG_SIDE, MAX_LONG_SIDE / 2)));
        assert_eq!(
            decoded(&image.bytes).dimensions(),
            (MAX_LONG_SIDE, MAX_LONG_SIDE / 2)
        );
        assert_eq!(image.is_animated, Some(false));
        assert!(image.blurhash.is_some());
        let thumbnail = image
            .thumbnail
            .unwrap_or_else(|| unreachable!("a large photo has a thumbnail"));
        assert_eq!(thumbnail.mime_type, mime::IMAGE_JPEG);
        assert_eq!(
            (thumbnail.width, thumbnail.height),
            (THUMBNAIL_LONG_SIDE, THUMBNAIL_LONG_SIDE / 2)
        );
        assert_eq!(
            decoded(&thumbnail.bytes).dimensions(),
            (thumbnail.width, thumbnail.height)
        );
        assert!(thumbnail.bytes.len() < image.bytes.len());
    }

    #[tokio::test(crate = "crate::testing::scoped")]
    async fn a_heavy_image_in_bounds_keeps_its_size_and_loses_bytes() {
        let png = encoded(photo(1000, 800), ImageFormat::Png);
        assert!(png.len() > ALREADY_SMALL_BYTES);
        let original_size = png.len();

        let image = prepare_outgoing_image(png, false).await;

        assert_eq!(image.reencoded_as, Some(mime::IMAGE_JPEG));
        assert_eq!(image.dimensions, Some((1000, 800)));
        assert!(image.bytes.len() < original_size);
    }

    #[tokio::test(crate = "crate::testing::scoped")]
    async fn a_small_image_without_metadata_stays_as_it_is() {
        let png = encoded(half_red(600, 400), ImageFormat::Png);

        let image = prepare_outgoing_image(png.clone(), false).await;

        assert_eq!(image.bytes, png);
        assert_eq!(image.reencoded_as, None);
        assert_eq!(image.dimensions, Some((600, 400)));
        assert!(image.blurhash.is_some());
        assert!(
            image.thumbnail.is_none(),
            "it is no larger than a thumbnail"
        );
    }

    #[tokio::test(crate = "crate::testing::scoped")]
    async fn a_jpeg_that_compression_would_grow_stays_as_it_is() {
        let mut bytes = Vec::new();
        JpegEncoder::new_with_quality(&mut bytes, 30)
            .encode_image(&photo(1900, 1400))
            .unwrap_or_else(|error| unreachable!("in-memory encoding failed: {error}"));
        assert!(bytes.len() > ALREADY_SMALL_BYTES);

        let image = prepare_outgoing_image(bytes.clone(), false).await;

        assert_eq!(image.bytes, bytes);
        assert_eq!(image.reencoded_as, None);
    }

    #[tokio::test(crate = "crate::testing::scoped")]
    async fn a_clean_animated_gif_stays_as_it_is_and_says_so() {
        let mut gif = Vec::new();
        {
            let mut encoder = GifEncoder::new(&mut gif);
            for color in [10, 200] {
                let frame = RgbaImage::from_pixel(1000, 500, Rgba([color, 0, 0, 255]));
                encoder
                    .encode_frame(image::Frame::new(frame))
                    .unwrap_or_else(|error| unreachable!("in-memory encoding failed: {error}"));
            }
        }

        let image = prepare_outgoing_image(gif.clone(), false).await;

        assert_eq!(image.bytes, gif);
        assert_eq!(image.reencoded_as, None);
        assert_eq!(image.is_animated, Some(true));
    }

    /// The encoder writes single frames only, so the still image becomes the
    /// one frame of a hand-built animation.
    fn animated_webp(width: u32, height: u32) -> Vec<u8> {
        const RIFF_HEADER_LENGTH: usize = 12;
        const ANIMATION_FLAG: u8 = 0x02;
        let u24 = |value: u32| value.to_le_bytes()[..3].to_vec();
        let chunk = |kind: &[u8; 4], payload: &[u8]| {
            let length = u32::try_from(payload.len()).unwrap_or_default();
            let padding = vec![0; payload.len() % 2];
            [kind.as_slice(), &length.to_le_bytes(), payload, &padding].concat()
        };
        let still = encoded(half_red(width, height), ImageFormat::WebP);
        let frame = [
            u24(0),
            u24(0),
            u24(width - 1),
            u24(height - 1),
            u24(100),
            vec![0],
            still[RIFF_HEADER_LENGTH..].to_vec(),
        ]
        .concat();
        let canvas = [
            vec![ANIMATION_FLAG, 0, 0, 0],
            u24(width - 1),
            u24(height - 1),
        ]
        .concat();
        let body = [
            b"WEBP".to_vec(),
            chunk(b"VP8X", &canvas),
            chunk(b"ANIM", &[0; 6]),
            chunk(b"ANMF", &frame),
        ]
        .concat();
        chunk(b"RIFF", &body)
    }

    #[tokio::test(crate = "crate::testing::scoped")]
    async fn an_animated_webp_stays_as_it_is_even_when_large() {
        let webp = animated_webp(3000, 100);

        let image = prepare_outgoing_image(webp.clone(), false).await;

        assert_eq!(image.bytes, webp);
        assert_eq!(image.reencoded_as, None);
        assert_eq!(image.is_animated, Some(true));
        assert_eq!(image.dimensions, Some((3000, 100)));
    }

    #[tokio::test(crate = "crate::testing::scoped")]
    async fn an_animated_webp_loses_its_metadata_and_keeps_its_frames() {
        let webp = animated_webp(300, 100);
        let exif_chunk = [
            b"EXIF".as_slice(),
            &u32::try_from(GPS_MARKER.len())
                .unwrap_or_default()
                .to_le_bytes(),
            GPS_MARKER,
            &vec![0; GPS_MARKER.len() % 2],
        ]
        .concat();
        let mut tagged = [webp.as_slice(), &exif_chunk].concat();
        let riff_size = u32::try_from(tagged.len() - 8).unwrap_or_default();
        tagged[4..8].copy_from_slice(&riff_size.to_le_bytes());

        let image = prepare_outgoing_image(tagged, false).await;

        assert_eq!(image.bytes, webp);
        assert_eq!(image.is_animated, Some(true));
    }

    #[tokio::test(crate = "crate::testing::scoped")]
    async fn a_still_webp_of_the_same_size_is_compressed() {
        let webp = encoded(half_red(3000, 100), ImageFormat::WebP);

        let image = prepare_outgoing_image(webp, false).await;

        assert_eq!(image.reencoded_as, Some(mime::IMAGE_JPEG));
        assert_eq!(image.is_animated, Some(false));
    }

    #[tokio::test(crate = "crate::testing::scoped")]
    async fn undecodable_bytes_are_refused_unless_sent_as_the_original() {
        assert!(is_refused(b"not an image".to_vec()).await);

        let image = prepare_outgoing_image(b"not an image".to_vec(), true).await;

        assert_eq!(image.bytes, b"not an image");
        assert_eq!(image.reencoded_as, None);
        assert_eq!(image.dimensions, None);
        assert_eq!(image.blurhash, None);
        assert!(image.thumbnail.is_none());
    }

    #[tokio::test(crate = "crate::testing::scoped")]
    async fn a_heic_photo_is_refused() {
        let heic = b"\0\0\0\x18ftypheic\0\0\0\0mif1heic GPSLatitude=31.2304".to_vec();

        assert!(is_refused(heic).await);
    }

    /// A few bytes that promise 2500 megapixels: the header is all there is,
    /// so this finishes at once unless the pixels get allocated.
    fn oversized_jpeg() -> Vec<u8> {
        const START_OF_FRAME: [u8; 2] = [0xFF, 0xC0];
        const HEIGHT_OFFSET: usize = 5;
        let mut bytes = jpeg(&half_red(8, 8));
        let frame = bytes
            .windows(2)
            .position(|window| window == START_OF_FRAME)
            .unwrap_or_else(|| unreachable!("a JPEG has a frame header"));
        let side = 50_000u16.to_be_bytes();
        bytes[frame + HEIGHT_OFFSET..frame + HEIGHT_OFFSET + 4]
            .copy_from_slice(&[side[0], side[1], side[0], side[1]]);
        bytes
    }

    #[tokio::test(crate = "crate::testing::scoped")]
    async fn an_image_declaring_a_huge_size_is_refused_without_decoding_it() {
        let declared = oversized_jpeg();

        assert!(decoder_within_budget(&declared, SENDING).is_none());
        assert!(is_refused(declared.clone()).await);

        let image = prepare_outgoing_image(declared.clone(), true).await;
        assert_eq!(image.bytes, declared);
        assert_eq!(image.dimensions, None);
    }

    #[test]
    fn the_memory_budget_covers_pixels_and_bytes() {
        let phone_photo = (12_000, 9_000);
        assert!(fits_memory_budget(phone_photo, 12_000 * 9_000 * 3, SENDING));
        assert!(!fits_memory_budget(
            phone_photo,
            MAX_DECODED_BYTES + 1,
            SENDING
        ));
        assert!(!fits_memory_budget((50_000, 50_000), 0, SENDING));
        assert!(!fits_memory_budget((u32::MAX, u32::MAX), 0, SENDING));
    }

    #[tokio::test(crate = "crate::testing::scoped")]
    async fn the_original_is_sent_byte_for_byte_with_a_thumbnail() {
        let original = with_jpeg_segment(&jpeg(&photo(3000, 1500)), 0xE1, &exif_segment(1));

        let image = prepare_outgoing_image(original.clone(), true).await;

        assert_eq!(image.bytes, original);
        assert_eq!(image.reencoded_as, None);
        assert_eq!(image.dimensions, Some((3000, 1500)));
        let thumbnail = image
            .thumbnail
            .unwrap_or_else(|| unreachable!("a large photo has a thumbnail"));
        assert!(!contains(&thumbnail.bytes, GPS_MARKER));
    }

    #[tokio::test(crate = "crate::testing::scoped")]
    async fn a_small_jpeg_loses_its_metadata_without_being_encoded_again() {
        let original = jpeg(&half_red(200, 100));
        let tagged = with_jpeg_segment(&original, 0xE1, &exif_segment(1));
        assert!(contains(&tagged, GPS_MARKER));

        let image = prepare_outgoing_image(tagged, false).await;

        assert_eq!(image.bytes, original);
        assert_eq!(image.reencoded_as, None);
    }

    #[tokio::test(crate = "crate::testing::scoped")]
    async fn a_jpeg_cut_short_is_encoded_again_when_it_still_decodes() {
        let tagged = with_jpeg_segment(&jpeg(&half_red(200, 100)), 0xE1, &exif_segment(1));
        let without_end = &tagged[..tagged.len() - 2];

        let image = prepare_outgoing_image(without_end.to_vec(), false).await;

        assert_eq!(image.reencoded_as, Some(mime::IMAGE_JPEG));
        assert!(!contains(&image.bytes, GPS_MARKER));
    }

    #[tokio::test(crate = "crate::testing::scoped")]
    async fn the_orientation_ends_up_in_the_pixels() {
        const ROTATED_90_CLOCKWISE: u16 = 6;
        let tagged = with_jpeg_segment(
            &jpeg(&half_red(200, 100)),
            0xE1,
            &exif_segment(ROTATED_90_CLOCKWISE),
        );

        let image = prepare_outgoing_image(tagged, false).await;

        assert_eq!(image.dimensions, Some((100, 200)));
        let pixels = decoded(&image.bytes).to_rgb8();
        assert_eq!(pixels.dimensions(), (100, 200));
        let top = pixels.get_pixel(50, 20);
        let bottom = pixels.get_pixel(50, 180);
        assert!(top[0] > top[2], "the left half turned to the top");
        assert!(bottom[2] > bottom[0]);
    }

    #[tokio::test(crate = "crate::testing::scoped")]
    async fn the_original_reports_the_size_it_is_displayed_at() {
        const ROTATED_90_CLOCKWISE: u16 = 6;
        let tagged = with_jpeg_segment(
            &jpeg(&half_red(200, 100)),
            0xE1,
            &exif_segment(ROTATED_90_CLOCKWISE),
        );

        let image = prepare_outgoing_image(tagged, true).await;

        assert_eq!(image.dimensions, Some((100, 200)));
    }

    #[tokio::test(crate = "crate::testing::scoped")]
    async fn a_small_png_with_text_stays_lossless_without_it() {
        let source = half_red(300, 200);
        let tagged = with_png_chunk(
            &encoded(source.clone(), ImageFormat::Png),
            b"tEXt",
            b"Comment\0GPSLatitude=31.2304",
        );

        let image = prepare_outgoing_image(tagged, false).await;

        assert_eq!(image.reencoded_as, None);
        assert!(!contains(&image.bytes, GPS_MARKER));
        assert_eq!(decoded(&image.bytes).to_rgb8(), source);
    }

    #[tokio::test(crate = "crate::testing::scoped")]
    async fn a_transparent_image_keeps_its_transparency() {
        let image = RgbaImage::from_fn(3000, 200, |x, _| {
            Rgba([200, 30, 30, if x < 1500 { 0 } else { 255 }])
        });

        let image = prepare_outgoing_image(encoded(image, ImageFormat::Png), false).await;

        assert_eq!(image.reencoded_as, Some(mime::IMAGE_PNG));
        let pixels = decoded(&image.bytes).to_rgba8();
        assert_eq!(pixels.width(), MAX_LONG_SIDE);
        assert_eq!(pixels.get_pixel(10, 10)[3], 0);
        let thumbnail = image
            .thumbnail
            .unwrap_or_else(|| unreachable!("a wide image has a thumbnail"));
        assert_eq!(thumbnail.mime_type, mime::IMAGE_PNG);
    }

    fn profile_for(colour_space: &[u8; 4]) -> Vec<u8> {
        let mut header = vec![7; 128];
        header[16..20].copy_from_slice(colour_space);
        [b"ICC_PROFILE\0\x01\x01".as_slice(), &header].concat()
    }

    #[tokio::test(crate = "crate::testing::scoped")]
    async fn the_colour_profile_survives_on_the_copy_and_its_thumbnail() {
        const APP2: u8 = 0xE2;
        let tagged = with_jpeg_segment(&jpeg(&photo(3000, 1000)), APP2, &profile_for(b"RGB "));

        let image = prepare_outgoing_image(tagged, false).await;

        assert_eq!(image.reencoded_as, Some(mime::IMAGE_JPEG));
        assert!(contains(&image.bytes, &[7; 16]));
        let thumbnail = image
            .thumbnail
            .unwrap_or_else(|| unreachable!("a wide image has a thumbnail"));
        assert!(contains(&thumbnail.bytes, &[7; 16]));
    }

    #[tokio::test(crate = "crate::testing::scoped")]
    async fn a_profile_of_another_colour_space_stays_behind() {
        const APP2: u8 = 0xE2;
        for colour_space in [b"CMYK", b"GRAY"] {
            let tagged =
                with_jpeg_segment(&jpeg(&photo(3000, 1000)), APP2, &profile_for(colour_space));

            let image = prepare_outgoing_image(tagged, false).await;

            assert_eq!(image.reencoded_as, Some(mime::IMAGE_JPEG));
            assert!(!contains(&image.bytes, &[7; 16]));
            let thumbnail = image
                .thumbnail
                .unwrap_or_else(|| unreachable!("a wide image has a thumbnail"));
            assert!(!contains(&thumbnail.bytes, &[7; 16]));
        }
    }

    #[tokio::test(crate = "crate::testing::scoped")]
    async fn a_gray_image_keeps_no_rgb_profile() {
        const APP2: u8 = 0xE2;
        let gray = image::GrayImage::from_fn(3000, 200, |x, y| image::Luma([(x ^ y) as u8]));
        let bytes = encoded(gray, ImageFormat::Jpeg);
        let tagged = with_jpeg_segment(&bytes, APP2, &profile_for(b"RGB "));

        let image = prepare_outgoing_image(tagged, false).await;

        assert!(!contains(&image.bytes, &[7; 16]));
    }

    #[test]
    fn the_file_name_follows_the_new_format() {
        assert_eq!(file_name_for("cat.PNG", &mime::IMAGE_JPEG), "cat.jpg");
        assert_eq!(file_name_for("a.b.webp", &mime::IMAGE_JPEG), "a.b.jpg");
        assert_eq!(file_name_for("photo", &mime::IMAGE_PNG), "photo.png");
        assert_eq!(file_name_for(".hidden", &mime::IMAGE_JPEG), ".hidden.jpg");
    }
}
