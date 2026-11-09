//! DIBs, the bitmaps of the Windows clipboard: a BMP file without its file
//! header.

use super::wic::Pixels;

const FILE_HEADER_SIZE: usize = 14;
const INFO_HEADER_SIZE: usize = 40;
const V5_HEADER_SIZE: usize = 124;
const BI_RGB: u32 = 0;
const BI_BITFIELDS: u32 = 3;
const LCS_SRGB: u32 = u32::from_be_bytes(*b"sRGB");
const LCS_GM_IMAGES: u32 = 4;

fn u16_at(bytes: &[u8], offset: usize) -> Option<u16> {
    Some(u16::from_le_bytes(
        bytes.get(offset..offset + 2)?.try_into().ok()?,
    ))
}

fn u32_at(bytes: &[u8], offset: usize) -> Option<u32> {
    Some(u32::from_le_bytes(
        bytes.get(offset..offset + 4)?.try_into().ok()?,
    ))
}

fn push_u16(bytes: &mut Vec<u8>, value: u16) {
    bytes.extend_from_slice(&value.to_le_bytes());
}

fn push_u32(bytes: &mut Vec<u8>, value: u32) {
    bytes.extend_from_slice(&value.to_le_bytes());
}

/// The `BITMAPINFOHEADER` fields up to the compression, then the size of the
/// pixels, and four fields this code leaves at zero.
fn info_header(
    bytes: &mut Vec<u8>,
    size: usize,
    pixels: &Pixels,
    bits: u16,
    compression: u32,
    image_size: usize,
) {
    push_u32(bytes, size as u32);
    push_u32(bytes, pixels.width);
    push_u32(bytes, pixels.height);
    push_u16(bytes, 1);
    push_u16(bytes, bits);
    push_u32(bytes, compression);
    push_u32(bytes, image_size as u32);
    bytes.extend_from_slice(&[0; 16]);
}

/// Flattened on white rather than kept as it is: this is what apps without
/// alpha show, and the colour under a transparent pixel is usually black.
pub fn opaque(pixels: &Pixels) -> Vec<u8> {
    let width = pixels.width as usize;
    let height = pixels.height as usize;
    let stride = (width * 3 + 3) & !3;
    let mut dib = Vec::with_capacity(INFO_HEADER_SIZE + stride * height);
    info_header(
        &mut dib,
        INFO_HEADER_SIZE,
        pixels,
        24,
        BI_RGB,
        stride * height,
    );
    for row in pixels.bgra.chunks_exact(width * 4).rev() {
        for pixel in row.as_chunks::<4>().0 {
            let alpha = u32::from(pixel[3]);
            for &channel in &pixel[..3] {
                dib.push(((u32::from(channel) * alpha + 255 * (255 - alpha) + 127) / 255) as u8);
            }
        }
        dib.resize(dib.len() + stride - width * 3, 0);
    }
    dib
}

/// 32 bits with an alpha mask, which apps that know alpha read it by.
pub fn with_alpha(pixels: &Pixels) -> Vec<u8> {
    let stride = pixels.width as usize * 4;
    let mut dib = Vec::with_capacity(V5_HEADER_SIZE + pixels.bgra.len());
    info_header(
        &mut dib,
        V5_HEADER_SIZE,
        pixels,
        32,
        BI_BITFIELDS,
        pixels.bgra.len(),
    );
    for mask in [0x00FF_0000, 0x0000_FF00, 0x0000_00FF, 0xFF00_0000] {
        push_u32(&mut dib, mask);
    }
    push_u32(&mut dib, LCS_SRGB);
    // End points and gamma, unused for sRGB.
    dib.extend_from_slice(&[0; 48]);
    push_u32(&mut dib, LCS_GM_IMAGES);
    // No profile, and the reserved field.
    dib.extend_from_slice(&[0; 12]);
    for row in pixels.bgra.chunks_exact(stride).rev() {
        dib.extend_from_slice(row);
    }
    dib
}

/// Whether a DIB with a `BITMAPV5HEADER` has an alpha mask. False for the
/// one the system derives from a source's `BITMAPINFOHEADER` DIB, which says
/// nothing that one does not.
pub fn declares_alpha(dib_v5: &[u8]) -> bool {
    u32_at(dib_v5, 0).is_some_and(|size| size as usize >= V5_HEADER_SIZE)
        && u32_at(dib_v5, 52).is_some_and(|mask| mask != 0)
}

/// The BMP file for [dib], which WIC needs to decode it; `None` when its
/// header does not fit its data.
///
/// WIC gives a DIB alpha only where an alpha mask declares it, so a fully
/// transparent one stays so, and the undefined fourth byte of a BI_RGB
/// pixel, which apps drawing through GDI leave at zero, comes out opaque.
pub fn as_bmp_file(dib: &[u8]) -> Option<Vec<u8>> {
    let header_size = u32_at(dib, 0)? as usize;
    let bits = u16_at(dib, 14)?;
    let compression = u32_at(dib, 16)?;
    let colors_used = u32_at(dib, 32)? as usize;
    if header_size < INFO_HEADER_SIZE || header_size > dib.len() {
        return None;
    }
    let palette_entries = match (colors_used, bits) {
        (0, bits) if bits <= 8 => 1 << bits,
        (colors_used, _) => colors_used,
    };
    // Larger headers have the masks as fields of their own.
    let mask_bytes = if header_size == INFO_HEADER_SIZE && compression == BI_BITFIELDS {
        12
    } else {
        0
    };
    let pixels_offset = palette_entries
        .checked_mul(4)?
        .checked_add(header_size + mask_bytes)?;
    if pixels_offset > dib.len() {
        return None;
    }
    let mut file = Vec::with_capacity(FILE_HEADER_SIZE + dib.len());
    file.extend_from_slice(b"BM");
    push_u32(&mut file, u32::try_from(FILE_HEADER_SIZE + dib.len()).ok()?);
    push_u32(&mut file, 0);
    push_u32(
        &mut file,
        u32::try_from(FILE_HEADER_SIZE + pixels_offset).ok()?,
    );
    file.extend_from_slice(dib);
    Some(file)
}
