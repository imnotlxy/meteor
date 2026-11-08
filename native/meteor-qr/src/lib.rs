//! QR codes read from camera frames with `rxing`.
//!
//! Every platform's camera hands its frames over as a grayscale plane, the
//! luma a camera produces anyway, to a [`Decoder`]. It decodes on a thread
//! of its own and drops whatever arrives while it is busy, so no camera or
//! UI thread ever waits for it and only the newest frame is ever read.

mod decoder;
pub mod ffi;

pub use decoder::Decoder;

use rxing::common::HybridBinarizer;
use rxing::qrcode::cpp_port::QrReader;
use rxing::{BarcodeFormat, BinaryBitmap, DecodeHints, Luma8Source, Reader};
use std::collections::HashSet;

/// One 8-bit luma sample per pixel, rows `stride` bytes apart.
#[derive(Clone, Copy, Debug)]
pub struct GrayPlane<'a> {
    pub data: &'a [u8],
    pub width: u32,
    pub height: u32,
    pub stride: usize,
}

impl GrayPlane<'_> {
    /// Whether `data` holds every row the dimensions promise.
    fn is_complete(&self) -> bool {
        let (width, height) = (self.width as usize, self.height as usize);
        width > 0
            && height > 0
            && self.stride >= width
            && (height - 1)
                .checked_mul(self.stride)
                .and_then(|start| start.checked_add(width))
                .is_some_and(|end| end <= self.data.len())
    }

    /// Appends the rows without their padding to `packed`.
    fn pack_into(&self, packed: &mut Vec<u8>) {
        let width = self.width as usize;
        packed.clear();
        packed.reserve(width * self.height as usize);
        for row in self.data.chunks(self.stride).take(self.height as usize) {
            packed.extend_from_slice(&row[..width]);
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct QrCode {
    /// The content as text, in the character set the code declares.
    pub text: String,
    /// The content as the code stores it, each byte segment as it is.
    /// Codes such as Matrix verification codes carry binary data, which no
    /// character set reads back intact.
    pub bytes: Vec<u8>,
}

/// Reads the QR code in `plane`, if there is one.
pub fn decode(plane: &GrayPlane) -> Option<QrCode> {
    let mut packed = Vec::new();
    decode_with(plane, &mut packed)
}

/// As [`decode`], packing the rows into `packed` when they are padded, so a
/// caller decoding frame after frame reuses one buffer.
fn decode_with(plane: &GrayPlane, packed: &mut Vec<u8>) -> Option<QrCode> {
    if !plane.is_complete() {
        return None;
    }
    let luma = if plane.stride == plane.width as usize {
        &plane.data[..plane.width as usize * plane.height as usize]
    } else {
        plane.pack_into(packed);
        packed.as_slice()
    };
    let source = Luma8Source::new_with_slice(luma, plane.width, plane.height).ok()?;
    let mut bitmap = BinaryBitmap::new(HybridBinarizer::new(source));
    let hints = DecodeHints {
        TryHarder: Some(true),
        PossibleFormats: Some(HashSet::from([BarcodeFormat::QR_CODE])),
        ..DecodeHints::default()
    };
    // The port of ZXing-C++'s reader, which `rxing` tries first itself, and
    // whose raw bytes are the content rather than the codewords.
    let result = QrReader.decode_with_hints(&mut bitmap, &hints).ok()?;
    let text = result.getText().to_owned();
    let bytes = result.getRawBytes().to_vec();
    Some(QrCode { text, bytes })
}

#[cfg(test)]
mod tests;
