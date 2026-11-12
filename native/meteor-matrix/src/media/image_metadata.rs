//! Removes metadata from an image file without touching its pixels, by
//! copying the parts of the container that describe them. This is what keeps
//! every frame of an animation, and every bit of a small photo.
//!
//! Each format is read to its end, because nothing stops metadata from
//! following the pixels. Whatever comes after the end of the image goes too,
//! such as the video of a motion photo.

use image::ImageFormat;
use std::{borrow::Cow, ops::Range};

/// An image file with its metadata gone.
pub(super) struct CleanedImage<'a> {
    /// Borrowed when there was nothing to remove.
    pub(super) bytes: Cow<'a, [u8]>,
    pub(super) is_animated: bool,
}

/// `None` when `bytes` cannot be followed to their end, or the format is one
/// this cannot read: then nothing can be said about what they carry.
pub(super) fn clean_image(format: ImageFormat, bytes: &[u8]) -> Option<CleanedImage<'_>> {
    match format {
        ImageFormat::Jpeg => clean_jpeg(bytes),
        ImageFormat::Png => clean_png(bytes),
        ImageFormat::WebP => clean_webp(bytes),
        ImageFormat::Gif => clean_gif(bytes),
        // The format has no place for metadata.
        ImageFormat::Bmp => Some(CleanedImage {
            bytes: Cow::Borrowed(bytes),
            is_animated: false,
        }),
        _ => None,
    }
}

/// The parts of a file to copy, in order.
#[derive(Default)]
struct KeptRanges(Vec<Range<usize>>);

impl KeptRanges {
    fn keep(&mut self, range: Range<usize>) {
        match self.0.last_mut() {
            Some(last) if last.end == range.start => last.end = range.end,
            _ => self.0.push(range),
        }
    }

    fn apply(self, bytes: &[u8]) -> Cow<'_, [u8]> {
        if let [only] = self.0.as_slice()
            && *only == (0..bytes.len())
        {
            return Cow::Borrowed(bytes);
        }
        Cow::Owned(
            self.0
                .into_iter()
                .filter_map(|range| bytes.get(range))
                .flatten()
                .copied()
                .collect(),
        )
    }
}

fn clean_jpeg(bytes: &[u8]) -> Option<CleanedImage<'_>> {
    const START_OF_IMAGE: [u8; 2] = [0xFF, 0xD8];
    const END_OF_IMAGE: u8 = 0xD9;
    const START_OF_SCAN: u8 = 0xDA;
    const TEMPORARY: u8 = 0x01;
    const RESTART_MARKERS: std::ops::RangeInclusive<u8> = 0xD0..=0xD7;

    if !bytes.starts_with(&START_OF_IMAGE) {
        return None;
    }
    let mut kept = KeptRanges::default();
    kept.keep(0..START_OF_IMAGE.len());
    let mut position = START_OF_IMAGE.len();
    loop {
        let start = position;
        if *bytes.get(position)? != 0xFF {
            return None;
        }
        // Any number of fill bytes may come before a marker.
        while *bytes.get(position)? == 0xFF {
            position += 1;
        }
        let marker = *bytes.get(position)?;
        position += 1;
        match marker {
            0x00 => return None,
            END_OF_IMAGE => {
                kept.keep(start..position);
                return Some(CleanedImage {
                    bytes: kept.apply(bytes),
                    is_animated: false,
                });
            }
            TEMPORARY => kept.keep(start..position),
            marker if RESTART_MARKERS.contains(&marker) => kept.keep(start..position),
            marker => {
                let length = bytes.get(position..position + 2)?;
                let length = usize::from(u16::from_be_bytes([*length.first()?, *length.get(1)?]));
                let payload = bytes.get(position + 2..position.checked_add(length)?)?;
                position += length;
                if is_pixel_describing_jpeg_segment(marker, payload) {
                    kept.keep(start..position);
                }
                if marker == START_OF_SCAN {
                    let scan_end = jpeg_scan_end(bytes, position)?;
                    kept.keep(position..scan_end);
                    position = scan_end;
                }
            }
        }
    }
}

/// Whether a JPEG holds its picture in passes over all of it. A decoder then
/// keeps every coefficient of the picture until the last pass is read.
pub(super) fn is_progressive_jpeg(bytes: &[u8]) -> bool {
    const START_OF_SCAN: u8 = 0xDA;
    const TABLES_AND_ARITHMETIC: [u8; 3] = [0xC4, 0xC8, 0xCC];
    let mut rest = bytes.get(2..).unwrap_or_default();
    loop {
        let [0xFF, marker, high, low, ..] = *rest else {
            return false;
        };
        match marker {
            // A fill byte before the marker.
            0xFF => rest = &rest[1..],
            START_OF_SCAN => return false,
            0xC0..=0xCF if !TABLES_AND_ARITHMETIC.contains(&marker) => {
                return matches!(marker, 0xC2 | 0xC6 | 0xCA | 0xCE);
            }
            _ => {
                let length = usize::from(u16::from_be_bytes([high, low]));
                rest = rest.get(2 + length..).unwrap_or_default();
            }
        }
    }
}

/// Of the application segments only JFIF (APP0), Adobe's colour transform
/// (APP14) and the colour profile (APP2) change how the pixels look. Vendors
/// put anything into the others, so those are not kept on the chance that
/// they are harmless.
fn is_pixel_describing_jpeg_segment(marker: u8, payload: &[u8]) -> bool {
    const JFIF: u8 = 0xE0;
    const COLOUR_PROFILE: u8 = 0xE2;
    const ADOBE: u8 = 0xEE;
    const COMMENT: u8 = 0xFE;
    match marker {
        JFIF | ADOBE => true,
        COLOUR_PROFILE => payload.starts_with(b"ICC_PROFILE\0"),
        COMMENT | 0xE1..=0xEF => false,
        _ => true,
    }
}

/// Where the coded data starting at `position` ends: at the first marker
/// other than a restart. `0xFF 0x00` is a coded `0xFF`.
fn jpeg_scan_end(bytes: &[u8], mut position: usize) -> Option<usize> {
    loop {
        position += bytes.get(position..)?.iter().position(|&b| b == 0xFF)?;
        match *bytes.get(position + 1)? {
            0x00 | 0xD0..=0xD7 => position += 2,
            0xFF => position += 1,
            _ => return Some(position),
        }
    }
}

fn clean_png(bytes: &[u8]) -> Option<CleanedImage<'_>> {
    const SIGNATURE: &[u8] = b"\x89PNG\r\n\x1a\n";
    const METADATA_CHUNKS: [&[u8]; 5] = [b"eXIf", b"tEXt", b"zTXt", b"iTXt", b"tIME"];
    /// Length, type and checksum.
    const CHUNK_OVERHEAD: usize = 12;

    if !bytes.starts_with(SIGNATURE) {
        return None;
    }
    let mut kept = KeptRanges::default();
    kept.keep(0..SIGNATURE.len());
    let mut position = SIGNATURE.len();
    let mut is_animated = false;
    loop {
        let (length, kind) = bytes.get(position..position + 8)?.split_at(4);
        let length = u32::from_be_bytes(length.try_into().ok()?) as usize;
        let end = position.checked_add(length)?.checked_add(CHUNK_OVERHEAD)?;
        bytes.get(position..end)?;
        if !METADATA_CHUNKS.contains(&kind) {
            kept.keep(position..end);
        }
        is_animated |= kind == b"acTL";
        position = end;
        if kind == b"IEND" {
            return Some(CleanedImage {
                bytes: kept.apply(bytes),
                is_animated,
            });
        }
    }
}

fn clean_webp(bytes: &[u8]) -> Option<CleanedImage<'_>> {
    const RIFF_SIZE_RANGE: Range<usize> = 4..8;
    const RIFF_HEADER_LENGTH: usize = 12;
    const CHUNK_HEADER_LENGTH: usize = 8;
    const ANIMATION_FLAG: u8 = 0x02;
    const XMP_FLAG: u8 = 0x04;
    const EXIF_FLAG: u8 = 0x08;

    if !bytes.starts_with(b"RIFF") || bytes.get(8..RIFF_HEADER_LENGTH)? != b"WEBP" {
        return None;
    }
    let riff_size = u32::from_le_bytes(bytes.get(RIFF_SIZE_RANGE)?.try_into().ok()?) as usize;
    let riff_end = riff_size.checked_add(RIFF_SIZE_RANGE.end)?;
    bytes.get(..riff_end)?;

    let mut kept = KeptRanges::default();
    kept.keep(0..RIFF_HEADER_LENGTH);
    let mut position = RIFF_HEADER_LENGTH;
    let mut extended_flags_at = None;
    while position < riff_end {
        let (kind, length) = bytes
            .get(position..position + CHUNK_HEADER_LENGTH)?
            .split_at(4);
        let length = u32::from_le_bytes(length.try_into().ok()?) as usize;
        let payload_start = position + CHUNK_HEADER_LENGTH;
        let payload_end = payload_start.checked_add(length)?;
        // Chunks are padded to an even size, though some writers leave out
        // the padding of the last one.
        let end = payload_end.saturating_add(length % 2).min(riff_end);
        if payload_end > riff_end {
            return None;
        }
        if kind == b"VP8X" {
            extended_flags_at = Some(payload_start);
        }
        if kind != b"EXIF" && kind != b"XMP " {
            kept.keep(position..end);
        }
        position = end;
    }

    let flags = extended_flags_at
        .and_then(|at| bytes.get(at))
        .copied()
        .unwrap_or(0);
    let is_animated = flags & ANIMATION_FLAG != 0;
    let declares_metadata = flags & (XMP_FLAG | EXIF_FLAG) != 0;
    let kept = kept.apply(bytes);
    if matches!(kept, Cow::Borrowed(_)) && !declares_metadata {
        return Some(CleanedImage {
            bytes: kept,
            is_animated,
        });
    }

    let mut cleaned = kept.into_owned();
    let size = u32::try_from(cleaned.len().checked_sub(RIFF_SIZE_RANGE.end)?).ok()?;
    cleaned
        .get_mut(RIFF_SIZE_RANGE)?
        .copy_from_slice(&size.to_le_bytes());
    if extended_flags_at.is_some() {
        // VP8X is the first chunk whenever there is one.
        *cleaned.get_mut(RIFF_HEADER_LENGTH + CHUNK_HEADER_LENGTH)? &= !(XMP_FLAG | EXIF_FLAG);
    }
    Some(CleanedImage {
        bytes: Cow::Owned(cleaned),
        is_animated,
    })
}

fn clean_gif(bytes: &[u8]) -> Option<CleanedImage<'_>> {
    const HEADER_LENGTH: usize = 13;
    const PACKED_FIELDS_AT: usize = 10;
    const IMAGE_DESCRIPTOR_LENGTH: usize = 10;
    const IMAGE_PACKED_FIELDS_AT: usize = 9;
    const IMAGE_SEPARATOR: u8 = 0x2C;
    const EXTENSION: u8 = 0x21;
    const TRAILER: u8 = 0x3B;
    const COMMENT: u8 = 0xFE;
    const APPLICATION: u8 = 0xFF;

    if !bytes.starts_with(b"GIF87a") && !bytes.starts_with(b"GIF89a") {
        return None;
    }
    let mut position = HEADER_LENGTH + gif_colour_table_length(*bytes.get(PACKED_FIELDS_AT)?);
    bytes.get(..position)?;
    let mut kept = KeptRanges::default();
    kept.keep(0..position);
    let mut frames = 0;
    loop {
        match bytes.get(position).copied() {
            Some(TRAILER) => {
                kept.keep(position..position + 1);
                break;
            }
            // Common enough among old encoders, and the image is complete.
            None => break,
            Some(IMAGE_SEPARATOR) => {
                let packed_fields = *bytes.get(position + IMAGE_PACKED_FIELDS_AT)?;
                let code_size_at =
                    position + IMAGE_DESCRIPTOR_LENGTH + gif_colour_table_length(packed_fields);
                bytes.get(code_size_at)?;
                let end = gif_sub_blocks_end(bytes, code_size_at + 1)?;
                kept.keep(position..end);
                frames += 1;
                position = end;
            }
            Some(EXTENSION) => {
                let label = *bytes.get(position + 1)?;
                let end = gif_sub_blocks_end(bytes, position + 2)?;
                let is_metadata = match label {
                    COMMENT => true,
                    APPLICATION => !is_gif_animation_control(bytes.get(position + 2..end)?),
                    _ => false,
                };
                if !is_metadata {
                    kept.keep(position..end);
                }
                position = end;
            }
            Some(_) => return None,
        }
    }
    Some(CleanedImage {
        bytes: kept.apply(bytes),
        is_animated: frames > 1,
    })
}

/// The packed fields of a screen or image descriptor say whether a colour
/// table follows, and how long it is.
fn gif_colour_table_length(packed_fields: u8) -> usize {
    if packed_fields & 0x80 == 0 {
        return 0;
    }
    3 << ((packed_fields & 0x07) + 1)
}

/// After the sub-blocks starting at `position`: each is a length and that many
/// bytes, up to a length of zero.
fn gif_sub_blocks_end(bytes: &[u8], mut position: usize) -> Option<usize> {
    loop {
        let length = usize::from(*bytes.get(position)?);
        position += 1 + length;
        if length == 0 {
            return Some(position);
        }
    }
}

/// The loop count of an animation, which an application extension carries
/// next to the ones holding XMP and the like.
fn is_gif_animation_control(sub_blocks: &[u8]) -> bool {
    const IDENTIFIER_LENGTH: usize = 11;
    let identifier = sub_blocks.get(1..=IDENTIFIER_LENGTH);
    sub_blocks.first() == Some(&(IDENTIFIER_LENGTH as u8))
        && matches!(identifier, Some(b"NETSCAPE2.0" | b"ANIMEXTS1.0"))
}

#[cfg(test)]
mod tests {
    use super::{CleanedImage, clean_image};
    use image::{
        AnimationDecoder, ImageFormat, Rgb, RgbImage, Rgba, RgbaImage,
        codecs::{gif::GifDecoder, gif::GifEncoder, jpeg::JpegEncoder},
    };
    use std::{borrow::Cow, io::Cursor};

    const SECRET: &[u8] = b"GPSLatitude=31.2304";

    fn clean(format: ImageFormat, bytes: &[u8]) -> CleanedImage<'_> {
        match clean_image(format, bytes) {
            Some(cleaned) => cleaned,
            None => unreachable!("the test image can be read"),
        }
    }

    fn jpeg_segment(marker: u8, payload: &[u8]) -> Vec<u8> {
        let length = u16::try_from(payload.len() + 2).unwrap_or(u16::MAX);
        [&[0xFF, marker], length.to_be_bytes().as_slice(), payload].concat()
    }

    fn jpeg_file() -> Vec<u8> {
        let image = RgbImage::from_fn(16, 16, |x, y| Rgb([x as u8 * 16, y as u8 * 16, 90]));
        let mut bytes = Vec::new();
        JpegEncoder::new_with_quality(&mut bytes, 80)
            .encode_image(&image)
            .unwrap_or_else(|error| unreachable!("in-memory encoding failed: {error}"));
        bytes
    }

    fn jpeg_scan(coded_data: &[u8]) -> Vec<u8> {
        [
            jpeg_segment(0xDA, &[1, 1, 0, 0, 63, 0]).as_slice(),
            coded_data,
        ]
        .concat()
    }

    #[test]
    fn metadata_between_progressive_scans_goes_and_the_scans_stay() {
        const STUFFED_AND_RESTARTED: &[u8] =
            &[1, 0xFF, 0x00, 2, 0xFF, 0xD0, 3, 0xFF, 0xFF, 0xD1, 4];
        let frame_header = jpeg_segment(0xC2, &[8, 0, 1, 0, 1, 1, 1, 0x11, 0]);
        let bytes = [
            &[0xFF, 0xD8][..],
            &frame_header,
            &jpeg_scan(STUFFED_AND_RESTARTED),
            &jpeg_segment(0xE1, SECRET),
            &jpeg_segment(0xFE, SECRET),
            &jpeg_scan(&[5, 6]),
            &[0xFF, 0xD9],
        ]
        .concat();
        let expected = [
            &[0xFF, 0xD8][..],
            &frame_header,
            &jpeg_scan(STUFFED_AND_RESTARTED),
            &jpeg_scan(&[5, 6]),
            &[0xFF, 0xD9],
        ]
        .concat();

        assert_eq!(clean(ImageFormat::Jpeg, &bytes).bytes.as_ref(), expected);
    }

    #[test]
    fn only_the_colour_profile_stays_of_the_jpeg_application_segments() {
        let original = jpeg_file();
        let profile = jpeg_segment(0xE2, b"ICC_PROFILE\0\x01\x01profile");
        let tagged = [
            &original[..2],
            &jpeg_segment(0xE1, SECRET),
            &jpeg_segment(0xE2, b"MPF\0GPSLatitude=31.2304"),
            &jpeg_segment(0xE3, SECRET),
            &jpeg_segment(0xED, SECRET),
            &profile,
            &original[2..],
        ]
        .concat();

        let cleaned = clean(ImageFormat::Jpeg, &tagged);

        let expected = [&original[..2], &profile, &original[2..]].concat();
        assert_eq!(cleaned.bytes.as_ref(), expected);
    }

    #[test]
    fn what_follows_the_end_of_a_jpeg_goes() {
        let original = jpeg_file();
        let with_trailer = [original.as_slice(), SECRET].concat();

        assert_eq!(
            clean(ImageFormat::Jpeg, &with_trailer).bytes.as_ref(),
            original
        );
    }

    #[test]
    fn a_clean_jpeg_is_not_copied() {
        let original = jpeg_file();

        assert!(matches!(
            clean(ImageFormat::Jpeg, &original).bytes,
            Cow::Borrowed(_)
        ));
    }

    fn png_chunk(kind: &[u8; 4], payload: &[u8]) -> Vec<u8> {
        let length = u32::try_from(payload.len()).unwrap_or_default();
        // The checksum is left to the decoder, which these tests do not use.
        [
            length.to_be_bytes().as_slice(),
            kind,
            payload,
            &[0, 0, 0, 0],
        ]
        .concat()
    }

    #[test]
    fn an_apng_loses_its_text_and_keeps_its_frames_and_colour_profile() {
        let signature = b"\x89PNG\r\n\x1a\n";
        let kept = [
            png_chunk(b"IHDR", &[0; 13]),
            png_chunk(b"iCCP", b"profile"),
            png_chunk(b"acTL", &[0, 0, 0, 2, 0, 0, 0, 0]),
            png_chunk(b"fcTL", &[0; 26]),
            png_chunk(b"IDAT", b"first frame"),
            png_chunk(b"fcTL", &[1; 26]),
            png_chunk(b"fdAT", b"second frame"),
        ];
        let removed = ["eXIf", "tEXt", "zTXt", "iTXt", "tIME"].map(|kind| {
            let kind: [u8; 4] = kind.as_bytes().try_into().unwrap_or_default();
            png_chunk(&kind, SECRET)
        });
        let end = png_chunk(b"IEND", &[]);
        let bytes = [
            signature.as_slice(),
            &kept[..2].concat(),
            &removed[..3].concat(),
            &kept[2..].concat(),
            &removed[3..].concat(),
            &end,
            SECRET,
        ]
        .concat();

        let cleaned = clean(ImageFormat::Png, &bytes);

        assert!(cleaned.is_animated);
        let expected = [signature.as_slice(), &kept.concat(), &end].concat();
        assert_eq!(cleaned.bytes.as_ref(), expected);
    }

    fn webp_chunk(kind: &[u8; 4], payload: &[u8]) -> Vec<u8> {
        let length = u32::try_from(payload.len()).unwrap_or_default();
        let padding = vec![0; payload.len() % 2];
        [kind.as_slice(), &length.to_le_bytes(), payload, &padding].concat()
    }

    fn webp_file(chunks: &[Vec<u8>]) -> Vec<u8> {
        webp_chunk(b"RIFF", &[b"WEBP".as_slice(), &chunks.concat()].concat())
    }

    #[test]
    fn an_animated_webp_loses_its_metadata_and_says_so_in_its_header() {
        const ANIMATION: u8 = 0x02;
        const XMP: u8 = 0x04;
        const EXIF: u8 = 0x08;
        const COLOUR_PROFILE: u8 = 0x20;
        let header = |flags: u8| webp_chunk(b"VP8X", &[flags, 0, 0, 0, 1, 0, 0, 1, 0, 0]);
        let frames = [
            webp_chunk(b"ICCP", b"profile"),
            webp_chunk(b"ANIM", &[0; 6]),
            webp_chunk(b"ANMF", b"first frame"),
            webp_chunk(b"ANMF", b"other frame"),
        ];
        let tagged = webp_file(
            &[
                vec![header(ANIMATION | XMP | EXIF | COLOUR_PROFILE)],
                frames.to_vec(),
                vec![webp_chunk(b"EXIF", SECRET), webp_chunk(b"XMP ", SECRET)],
            ]
            .concat(),
        );

        let cleaned = clean(ImageFormat::WebP, &tagged);

        assert!(cleaned.is_animated);
        let expected =
            webp_file(&[vec![header(ANIMATION | COLOUR_PROFILE)], frames.to_vec()].concat());
        assert_eq!(cleaned.bytes.as_ref(), expected);
    }

    fn gif_block(sub_blocks: &[&[u8]]) -> Vec<u8> {
        let mut bytes = Vec::new();
        for block in sub_blocks {
            bytes.push(u8::try_from(block.len()).unwrap_or(u8::MAX));
            bytes.extend_from_slice(block);
        }
        bytes.push(0);
        bytes
    }

    fn animated_gif() -> Vec<u8> {
        let mut bytes = Vec::new();
        {
            let mut encoder = GifEncoder::new(&mut bytes);
            encoder
                .set_repeat(image::codecs::gif::Repeat::Infinite)
                .unwrap_or_else(|error| unreachable!("in-memory encoding failed: {error}"));
            for color in [10, 120, 240] {
                let frame = RgbaImage::from_pixel(8, 8, Rgba([color, 0, 0, 255]));
                encoder
                    .encode_frame(image::Frame::new(frame))
                    .unwrap_or_else(|error| unreachable!("in-memory encoding failed: {error}"));
            }
        }
        bytes
    }

    fn gif_frames(bytes: &[u8]) -> usize {
        match GifDecoder::new(Cursor::new(bytes)) {
            Ok(decoder) => decoder.into_frames().count(),
            Err(error) => unreachable!("the GIF does not decode: {error}"),
        }
    }

    #[test]
    fn a_gif_loses_comments_and_xmp_and_keeps_its_frames_and_loop() {
        let original = animated_gif();
        let loop_block_at = original
            .windows(11)
            .position(|window| window == b"NETSCAPE2.0")
            .unwrap_or_else(|| unreachable!("the encoder writes the loop count"))
            - 3;
        let comment = [&[0x21, 0xFE][..], &gif_block(&[SECRET])].concat();
        let xmp = [
            &[0x21, 0xFF][..],
            &gif_block(&[b"XMP DataXMP", SECRET, b"more"]),
        ]
        .concat();
        let end = original.len() - 1;
        let tagged = [
            &original[..loop_block_at],
            &comment,
            &xmp,
            &original[loop_block_at..end],
            &comment,
            &original[end..],
        ]
        .concat();
        assert_eq!(gif_frames(&tagged), 3);

        let cleaned = clean(ImageFormat::Gif, &tagged);

        assert!(cleaned.is_animated);
        assert_eq!(cleaned.bytes.as_ref(), original);
        assert_eq!(gif_frames(&cleaned.bytes), 3);
    }

    #[test]
    fn a_format_it_cannot_read_stays_unknown() {
        assert!(clean_image(ImageFormat::Tiff, b"II*\0").is_none());
    }

    #[test]
    fn truncated_files_are_not_vouched_for() {
        let jpeg = jpeg_file();
        for cut in 0..jpeg.len() {
            assert!(clean_image(ImageFormat::Jpeg, &jpeg[..cut]).is_none());
        }
        let webp = webp_file(&[webp_chunk(b"VP8 ", b"pixels")]);
        for cut in 0..webp.len() {
            assert!(clean_image(ImageFormat::WebP, &webp[..cut]).is_none());
        }
        let png = [
            b"\x89PNG\r\n\x1a\n".as_slice(),
            &png_chunk(b"IHDR", &[0; 13]),
            &png_chunk(b"IEND", &[]),
        ]
        .concat();
        for cut in 0..png.len() {
            assert!(clean_image(ImageFormat::Png, &png[..cut]).is_none());
        }
    }

    #[test]
    fn a_truncated_gif_does_not_panic() {
        let gif = animated_gif();
        for cut in 0..gif.len() {
            let _ = clean_image(ImageFormat::Gif, &gif[..cut]);
        }
    }
}
