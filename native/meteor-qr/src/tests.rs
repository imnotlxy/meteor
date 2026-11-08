use super::{Decoder, GrayPlane, QrCode, decode, ffi};
use std::sync::mpsc::{Receiver, channel, sync_channel};
use std::time::Duration;

/// A grayscale picture of a QR code, padded rows included.
struct Picture {
    data: Vec<u8>,
    width: u32,
    height: u32,
    stride: usize,
}

impl Picture {
    fn plane(&self) -> GrayPlane<'_> {
        GrayPlane {
            data: &self.data,
            width: self.width,
            height: self.height,
            stride: self.stride,
        }
    }
}

struct Look {
    /// Pixels per module.
    scale: usize,
    dark: u8,
    light: u8,
    /// Bytes after each row.
    padding: usize,
    /// Turned clockwise about the picture's centre, in degrees.
    angle: f64,
}

const PLAIN: Look = Look {
    scale: 4,
    dark: 0,
    light: 255,
    padding: 0,
    angle: 0.0,
};

fn picture(content: &[u8], look: &Look) -> Picture {
    let code = match qrcode::QrCode::new(content) {
        Ok(code) => code,
        Err(error) => panic!("the test code could not be made: {error}"),
    };
    let modules = code.width();
    let colors = code.to_colors();
    let is_dark = |x: isize, y: isize| {
        (0..modules as isize).contains(&x)
            && (0..modules as isize).contains(&y)
            && colors[y as usize * modules + x as usize] == qrcode::Color::Dark
    };
    // Room for the quiet zone, and for the corners of a turned code.
    let side = (modules + 8) * look.scale * 3 / 2;
    let stride = side + look.padding;
    let centre = side as f64 / 2.0;
    let (sin, cos) = look.angle.to_radians().sin_cos();
    let mut data = vec![0x5a; stride * side];
    for y in 0..side {
        for x in 0..side {
            let (dx, dy) = (x as f64 + 0.5 - centre, y as f64 + 0.5 - centre);
            let (u, v) = (dx * cos + dy * sin, -dx * sin + dy * cos);
            let half = (modules * look.scale) as f64 / 2.0;
            let module = |at: f64| ((at + half) / look.scale as f64).floor() as isize;
            data[y * stride + x] = if is_dark(module(u), module(v)) {
                look.dark
            } else {
                look.light
            };
        }
    }
    Picture {
        data,
        width: side as u32,
        height: side as u32,
        stride,
    }
}

fn read(picture: &Picture) -> Option<QrCode> {
    decode(&picture.plane())
}

fn text_of(picture: &Picture) -> Option<String> {
    read(picture).map(|code| code.text)
}

const LINK: &[u8] = b"https://matrix.to/#/@alice:example.org";

#[test]
fn a_plain_code_is_read() {
    assert_eq!(
        text_of(&picture(LINK, &PLAIN)).as_deref(),
        Some("https://matrix.to/#/@alice:example.org")
    );
}

#[test]
fn padded_rows_are_read_past_their_padding() {
    for padding in [1, 3, 64] {
        let look = Look { padding, ..PLAIN };
        assert_eq!(
            read(&picture(LINK, &look)).map(|code| code.bytes),
            Some(LINK.to_vec()),
            "{padding} bytes of padding"
        );
    }
}

#[test]
fn turned_codes_are_read() {
    for angle in [90.0, 180.0, 270.0, 20.0, -35.0] {
        let look = Look {
            angle,
            scale: 6,
            ..PLAIN
        };
        assert_eq!(
            read(&picture(LINK, &look)).map(|code| code.bytes),
            Some(LINK.to_vec()),
            "turned by {angle} degrees"
        );
    }
}

#[test]
fn a_low_contrast_code_is_read() {
    let look = Look {
        dark: 100,
        light: 140,
        ..PLAIN
    };
    assert_eq!(
        read(&picture(LINK, &look)).map(|code| code.bytes),
        Some(LINK.to_vec())
    );
}

#[test]
fn binary_content_comes_back_byte_for_byte() {
    // Like a verification code: a prefix, then bytes that are no text.
    let mut content = b"MATRIX\x02\x00".to_vec();
    content.extend((0..=255u8).step_by(7));
    content.extend([0xff, 0xfe, 0x80, 0x00]);
    assert_eq!(
        read(&picture(&content, &PLAIN)).map(|code| code.bytes),
        Some(content)
    );
}

#[test]
fn pictures_without_a_code_read_as_none() {
    let blank = Picture {
        data: vec![200; 64 * 48],
        width: 64,
        height: 48,
        stride: 64,
    };
    assert_eq!(read(&blank), None);
    let mut noise = Vec::with_capacity(320 * 240);
    let mut seed = 0x2545_f491_u32;
    for _ in 0..320 * 240 {
        seed ^= seed << 13;
        seed ^= seed >> 17;
        seed ^= seed << 5;
        noise.push(seed as u8);
    }
    let noise = Picture {
        data: noise,
        width: 320,
        height: 240,
        stride: 320,
    };
    assert_eq!(read(&noise), None);
}

#[test]
fn planes_shorter_than_their_dimensions_are_refused() {
    let code = picture(LINK, &PLAIN);
    let cut = GrayPlane {
        data: &code.data[..code.data.len() - 1],
        ..code.plane()
    };
    assert_eq!(decode(&cut), None);
    let narrow_stride = GrayPlane {
        stride: code.width as usize - 1,
        ..code.plane()
    };
    assert_eq!(decode(&narrow_stride), None);
    let empty = GrayPlane {
        data: &[],
        width: 0,
        height: 0,
        stride: 0,
    };
    assert_eq!(decode(&empty), None);
}

fn next(codes: &Receiver<QrCode>) -> QrCode {
    match codes.recv_timeout(Duration::from_secs(20)) {
        Ok(code) => code,
        Err(error) => panic!("no code was reported: {error}"),
    }
}

#[test]
fn a_frame_offered_while_decoding_is_dropped() {
    let (codes, reported) = channel();
    // Holds the decoder's thread in the report until the test lets it go.
    let (proceed, wait) = sync_channel::<()>(0);
    let decoder = match Decoder::new(move |code| {
        let _ = codes.send(code);
        let _ = wait.recv();
    }) {
        Ok(decoder) => decoder,
        Err(error) => panic!("the decoder did not start: {error}"),
    };
    let first = picture(b"first", &PLAIN);
    let second = picture(b"second", &PLAIN);
    assert!(decoder.offer(&first.plane()));
    assert_eq!(next(&reported).text, "first");
    assert!(
        !decoder.offer(&second.plane()),
        "taken while the first was still being handled"
    );
    let _ = proceed.send(());
    // Taken again as soon as the decoder's thread is free; nothing was
    // queued, so the second code is only read now.
    while !decoder.offer(&second.plane()) {
        std::thread::yield_now();
    }
    assert_eq!(next(&reported).text, "second");
    let _ = proceed.send(());
}

#[test]
fn the_same_code_is_reported_once_in_a_row() {
    let (codes, reported) = channel();
    let decoder = match Decoder::new(move |code| {
        let _ = codes.send(code);
    }) {
        Ok(decoder) => decoder,
        Err(error) => panic!("the decoder did not start: {error}"),
    };
    let same = picture(b"same", &PLAIN);
    let other = picture(b"other", &PLAIN);
    for picture in [&same, &same, &same, &other] {
        while !decoder.offer(&picture.plane()) {
            std::thread::yield_now();
        }
    }
    assert_eq!(next(&reported).text, "same");
    assert_eq!(next(&reported).text, "other");
    drop(decoder);
    assert!(
        reported.recv().is_err(),
        "nothing but the two codes was reported"
    );
}

#[test]
fn the_decoder_thread_ends_with_the_last_handle() {
    let (codes, reported) = channel::<QrCode>();
    let decoder = match Decoder::new(move |code| {
        let _ = codes.send(code);
    }) {
        Ok(decoder) => decoder,
        Err(error) => panic!("the decoder did not start: {error}"),
    };
    let handle = ffi::into_raw(decoder);
    let second = unsafe { ffi::retain(handle) };
    unsafe { ffi::release(handle) };
    let code = picture(LINK, &PLAIN);
    let taken = unsafe {
        ffi::offer(
            second,
            code.data.as_ptr(),
            code.data.len(),
            code.width,
            code.height,
            code.stride,
        )
    };
    assert!(taken, "the second handle still reaches the decoder");
    assert_eq!(next(&reported).bytes, LINK);
    unsafe { ffi::release(second) };
    // The thread drops the callback, and with it the sender, as it ends.
    assert!(reported.recv().is_err());
}
