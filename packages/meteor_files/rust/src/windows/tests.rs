//! Drives the clipboard code against the real clipboard: what it copies is
//! read back the way Win32 apps read it, and what it pastes is placed the way
//! they place it. The test thread is single-threaded and pumps messages while
//! it waits, like the platform thread Dart calls from.

use std::sync::mpsc;

use meteor_net::testing::scratch_dir;
use windows::Win32::Foundation::{HANDLE, HGLOBAL, LPARAM, WPARAM};
use windows::Win32::System::Com::{COINIT_APARTMENTTHREADED, CoInitializeEx, CoUninitialize};
use windows::Win32::System::DataExchange::{
    CloseClipboard, EmptyClipboard, GetClipboardData, IsClipboardFormatAvailable, OpenClipboard,
    RegisterClipboardFormatW, SetClipboardData,
};
use windows::Win32::System::Memory::{
    GMEM_MOVEABLE, GlobalAlloc, GlobalLock, GlobalSize, GlobalUnlock,
};
use windows::Win32::System::Ole::{CF_BITMAP, CF_DIB, CF_DIBV5, CF_HDROP, CF_UNICODETEXT};
use windows::Win32::System::Threading::GetCurrentThreadId;
use windows::Win32::UI::WindowsAndMessaging::{
    DispatchMessageW, GetMessageW, MSG, PM_NOREMOVE, PeekMessageW, PostThreadMessageW, WM_APP,
};
use windows_core::HSTRING;

use super::wic::{self, Pixels};
use crate::clipboard::{Copied, ImageError, ImageToCopy, Paste};

const BI_RGB: u32 = 0;
const BI_BITFIELDS: u32 = 3;
const WM_REPLIED: u32 = WM_APP + 1;

/// The apartment the Flutter runner gives the platform thread.
struct PlatformThread;

impl PlatformThread {
    fn enter() -> Self {
        // SAFETY: balanced by `drop` on the test's own thread.
        let result = unsafe { CoInitializeEx(None, COINIT_APARTMENTTHREADED) };
        assert!(result.is_ok(), "CoInitializeEx: {result:?}");
        let mut message = MSG::default();
        // SAFETY: creates the thread's message queue, so replies can be
        // posted to it.
        let _ = unsafe { PeekMessageW(&mut message, None, 0, 0, PM_NOREMOVE) };
        Self
    }
}

impl Drop for PlatformThread {
    fn drop(&mut self) {
        // SAFETY: `enter` initialized COM on this thread.
        unsafe { CoUninitialize() };
    }
}

/// Runs [start] and pumps messages until it replies.
fn wait_for<T: Send + 'static>(start: impl FnOnce(Box<dyn FnOnce(T) + Send>)) -> T {
    // SAFETY: plain query.
    let thread = unsafe { GetCurrentThreadId() };
    let (sender, receiver) = mpsc::channel();
    start(Box::new(move |value| {
        let _ = sender.send(value);
        // SAFETY: the queue exists from `PlatformThread::enter`.
        let _ = unsafe { PostThreadMessageW(thread, WM_REPLIED, WPARAM(0), LPARAM(0)) };
    }));
    loop {
        if let Ok(value) = receiver.try_recv() {
            return value;
        }
        let mut message = MSG::default();
        // SAFETY: plain message loop on the current thread.
        let got = unsafe { GetMessageW(&mut message, None, 0, 0) };
        assert!(got.0 > 0, "the message loop ended");
        // SAFETY: as above.
        unsafe { DispatchMessageW(&message) };
    }
}

fn paste() -> Paste {
    wait_for(super::paste)
}

fn copy(image: ImageToCopy) -> Copied {
    let prepared = std::thread::spawn(move || super::prepare_copy(image))
        .join()
        .unwrap_or_else(|_| panic!("preparing the copy panicked"));
    super::copy(prepared.unwrap_or_else(|| panic!("the copy was not prepared")))
}

fn registered(name: &str) -> u32 {
    // SAFETY: plain call with a NUL-terminated name.
    unsafe { RegisterClipboardFormatW(&HSTRING::from(name)) }
}

fn is_available(format: u32) -> bool {
    // SAFETY: plain query.
    unsafe { IsClipboardFormatAvailable(format) }.is_ok()
}

/// Puts [formats] on the clipboard the way Win32 apps do.
fn place(formats: &[(u32, Vec<u8>)]) {
    // SAFETY: the clipboard is opened and closed here, and takes over each
    // block it is given.
    unsafe {
        OpenClipboard(None).unwrap_or_else(|error| panic!("OpenClipboard: {error}"));
        EmptyClipboard().unwrap_or_else(|error| panic!("EmptyClipboard: {error}"));
        for (format, bytes) in formats {
            let memory = GlobalAlloc(GMEM_MOVEABLE, bytes.len())
                .unwrap_or_else(|error| panic!("GlobalAlloc: {error}"));
            std::ptr::copy_nonoverlapping(bytes.as_ptr(), GlobalLock(memory).cast(), bytes.len());
            let _ = GlobalUnlock(memory);
            SetClipboardData(*format, Some(HANDLE(memory.0)))
                .unwrap_or_else(|error| panic!("SetClipboardData: {error}"));
        }
        CloseClipboard().unwrap_or_else(|error| panic!("CloseClipboard: {error}"));
    }
}

/// What Win32 apps get for [format]; empty when it is missing.
fn fetch(format: u32) -> Vec<u8> {
    // SAFETY: the block belongs to the clipboard, which stays open while it
    // is copied.
    unsafe {
        OpenClipboard(None).unwrap_or_else(|error| panic!("OpenClipboard: {error}"));
        let bytes = match GetClipboardData(format) {
            Ok(handle) => {
                let memory = HGLOBAL(handle.0);
                let start = GlobalLock(memory).cast::<u8>();
                let bytes = std::slice::from_raw_parts(start, GlobalSize(memory)).to_vec();
                let _ = GlobalUnlock(memory);
                bytes
            }
            Err(_) => Vec::new(),
        };
        let _ = CloseClipboard();
        bytes
    }
}

/// A red opaque pixel over a half transparent green one over a fully
/// transparent one whose colour must not show, in a column.
fn sample_pixels() -> Pixels {
    Pixels {
        width: 1,
        height: 3,
        bgra: vec![0, 0, 255, 255, 0, 255, 0, 128, 0, 0, 0, 0],
    }
}

fn sample_png() -> Vec<u8> {
    let _apartment = wic::Apartment::join();
    wic::encode_png(&sample_pixels()).unwrap_or_else(|| panic!("WIC encodes the sample"))
}

fn decoded(bytes: &[u8]) -> Pixels {
    let _apartment = wic::Apartment::join();
    wic::decode(bytes).unwrap_or_else(|| panic!("WIC decodes {} bytes", bytes.len()))
}

fn png_copy(png: Vec<u8>) -> ImageToCopy {
    ImageToCopy {
        png,
        original: Vec::new(),
        original_mime_type: None,
    }
}

fn pasted_image() -> (Vec<u8>, &'static str) {
    match paste() {
        Paste::Image { bytes, mime_type } => (bytes, mime_type),
        other => panic!("pasted {other:?} rather than an image"),
    }
}

fn pasted_pixels() -> Vec<u8> {
    decoded(&pasted_image().0).bgra
}

fn u16_le(bytes: &mut Vec<u8>, value: u16) {
    bytes.extend_from_slice(&value.to_le_bytes());
}

fn u32_le(bytes: &mut Vec<u8>, value: u32) {
    bytes.extend_from_slice(&value.to_le_bytes());
}

/// A one pixel wide `BITMAPINFOHEADER` DIB.
fn dib(height: i32, bits: u16, compression: u32, colors_used: u32, rest: &[u8]) -> Vec<u8> {
    let mut dib = Vec::new();
    u32_le(&mut dib, 40);
    u32_le(&mut dib, 1);
    u32_le(&mut dib, height as u32);
    u16_le(&mut dib, 1);
    u16_le(&mut dib, bits);
    u32_le(&mut dib, compression);
    dib.extend_from_slice(&[0; 12]);
    u32_le(&mut dib, colors_used);
    u32_le(&mut dib, 0);
    dib.extend_from_slice(rest);
    dib
}

/// A one pixel `BITMAPV5HEADER` DIB of 32 bits, with BGRA masks.
fn dib_v5(compression: u32, pixel: [u8; 4]) -> Vec<u8> {
    let mut dib = Vec::new();
    u32_le(&mut dib, 124);
    u32_le(&mut dib, 1);
    u32_le(&mut dib, 1);
    u16_le(&mut dib, 1);
    u16_le(&mut dib, 32);
    u32_le(&mut dib, compression);
    dib.extend_from_slice(&[0; 20]);
    for mask in [0x00FF_0000, 0x0000_FF00, 0x0000_00FF, 0xFF00_0000] {
        u32_le(&mut dib, mask);
    }
    // LCS_sRGB, then end points, gamma, intent and profile, all unused.
    dib.extend_from_slice(b"BGRs");
    dib.extend_from_slice(&[0; 64]);
    assert_eq!(dib.len(), 124);
    dib.extend_from_slice(&pixel);
    dib
}

/// A `DROPFILES` with wide paths, as Explorer copies files.
fn file_drop(paths: &[&std::path::Path]) -> Vec<u8> {
    let mut drop = Vec::new();
    u32_le(&mut drop, 20);
    drop.extend_from_slice(&[0; 12]);
    u32_le(&mut drop, 1);
    for path in paths {
        for unit in path.as_os_str().to_string_lossy().encode_utf16().chain([0]) {
            u16_le(&mut drop, unit);
        }
    }
    u16_le(&mut drop, 0);
    drop
}

/// Fails the test with a clear message if [condition] is false.
fn check(condition: bool, what: &str) {
    assert!(condition, "{what}");
}

#[test]
fn copying_offers_every_format() {
    let _thread = PlatformThread::enter();
    let png = sample_png();
    assert_eq!(copy(png_copy(png.clone())), Copied::Done);
    for format in [CF_DIB.0, CF_DIBV5.0, CF_BITMAP.0] {
        check(
            is_available(u32::from(format)),
            &format!("format {format} offered"),
        );
    }
    check(is_available(registered("PNG")), "PNG offered");
    check(!is_available(registered("GIF")), "no GIF offered");
    check(
        fetch(registered("PNG")).starts_with(&png),
        "the PNG is offered as it is",
    );
}

/// Apps without alpha show this, and black where it is transparent if they
/// get the pixels as they are.
#[test]
fn the_dib_is_flattened_on_white() {
    let _thread = PlatformThread::enter();
    assert_eq!(copy(png_copy(sample_png())), Copied::Done);
    let dib = fetch(u32::from(CF_DIB.0));
    assert_eq!(&dib[..4], &40u32.to_le_bytes(), "a BITMAPINFOHEADER");
    assert_eq!(&dib[14..16], &24u16.to_le_bytes(), "24 bits");
    assert_eq!(&dib[8..12], &3u32.to_le_bytes(), "bottom up");
    assert_eq!(
        dib[40..52],
        [255, 255, 255, 0, 127, 255, 127, 0, 0, 0, 255, 0]
    );
}

#[test]
fn the_dib_v5_keeps_alpha() {
    let _thread = PlatformThread::enter();
    assert_eq!(copy(png_copy(sample_png())), Copied::Done);
    let dib = fetch(u32::from(CF_DIBV5.0));
    assert_eq!(&dib[..4], &124u32.to_le_bytes(), "a BITMAPV5HEADER");
    assert_eq!(&dib[52..56], &0xFF00_0000u32.to_le_bytes(), "an alpha mask");
    assert_eq!(dib[124..136], [0, 0, 0, 0, 0, 255, 0, 128, 0, 0, 255, 255]);
}

/// Paint and other old apps paste `CF_BITMAP`, which the system would
/// otherwise derive from the DIB with alpha.
#[test]
fn the_bitmap_old_apps_paste_is_flattened_on_white() {
    use windows::Win32::Graphics::Gdi::{
        CreateCompatibleDC, DeleteDC, GetPixel, HBITMAP, SelectObject,
    };
    let _thread = PlatformThread::enter();
    assert_eq!(copy(png_copy(sample_png())), Copied::Done);
    // SAFETY: the bitmap belongs to the clipboard, which stays open while it
    // is selected into a context of its own.
    let colors = unsafe {
        OpenClipboard(None).unwrap_or_else(|error| panic!("OpenClipboard: {error}"));
        let bitmap = GetClipboardData(u32::from(CF_BITMAP.0))
            .unwrap_or_else(|error| panic!("no CF_BITMAP: {error}"));
        let context = CreateCompatibleDC(None);
        let previous = SelectObject(context, HBITMAP(bitmap.0).into());
        let colors = [0, 1, 2].map(|y| GetPixel(context, 0, y).0);
        SelectObject(context, previous);
        let _ = DeleteDC(context);
        let _ = CloseClipboard();
        colors
    };
    assert_eq!(colors, [0x0000_00FF, 0x007F_FF7F, 0x00FF_FFFF]);
}

#[test]
fn an_undecodable_png_is_not_copied() {
    let _thread = PlatformThread::enter();
    check(
        super::prepare_copy(png_copy(vec![1, 2, 3])).is_none(),
        "nothing to copy",
    );
}

#[test]
fn an_original_is_offered_in_the_format_apps_know_it_by() {
    let _thread = PlatformThread::enter();
    let copy_with = |mime_type: &str| {
        copy(ImageToCopy {
            png: sample_png(),
            original: vec![1, 2, 3],
            original_mime_type: Some(mime_type.to_owned()),
        })
    };
    assert_eq!(copy_with("image/gif"), Copied::Done);
    check(
        fetch(registered("GIF")).starts_with(&[1, 2, 3]),
        "GIF offered",
    );
    check(is_available(registered("PNG")), "PNG offered next to a GIF");
    assert_eq!(copy_with("image/jpeg"), Copied::Done);
    check(is_available(registered("JFIF")), "JFIF offered");
    check(!is_available(registered("GIF")), "no GIF next to a JPEG");
    assert_eq!(copy_with("image/png"), Copied::Done);
    check(!is_available(registered("JFIF")), "no JFIF next to a PNG");
}

#[test]
fn what_was_copied_pastes_as_the_png() {
    let _thread = PlatformThread::enter();
    let png = sample_png();
    assert_eq!(copy(png_copy(png.clone())), Copied::Done);
    let (bytes, mime_type) = pasted_image();
    assert_eq!(mime_type, "image/png");
    check(bytes.starts_with(&png), "the PNG pastes as it is");
}

#[test]
fn a_bottom_up_dib_pastes_as_png() {
    let _thread = PlatformThread::enter();
    place(&[(
        u32::from(CF_DIB.0),
        dib(2, 24, BI_RGB, 0, &[255, 0, 0, 0, 0, 0, 255, 0]),
    )]);
    let (png, mime_type) = pasted_image();
    assert_eq!(mime_type, "image/png");
    let pixels = decoded(&png);
    assert_eq!(pixels.height, 2);
    assert_eq!(pixels.bgra, [0, 0, 255, 255, 255, 0, 0, 255]);
}

#[test]
fn a_top_down_dib_pastes_the_right_way_up() {
    let _thread = PlatformThread::enter();
    place(&[(
        u32::from(CF_DIB.0),
        dib(-2, 24, BI_RGB, 0, &[0, 0, 255, 0, 255, 0, 0, 0]),
    )]);
    assert_eq!(pasted_pixels(), [0, 0, 255, 255, 255, 0, 0, 255]);
}

/// The fourth byte of a BI_RGB pixel is undefined, and apps drawing through
/// GDI leave it at zero.
#[test]
fn a_zero_alpha_dib_is_opaque() {
    let _thread = PlatformThread::enter();
    place(&[(u32::from(CF_DIB.0), dib(1, 32, BI_RGB, 0, &[10, 20, 30, 0]))]);
    assert_eq!(pasted_pixels(), [10, 20, 30, 255]);
}

#[test]
fn a_fully_transparent_dib_v5_stays_transparent() {
    let _thread = PlatformThread::enter();
    place(&[(u32::from(CF_DIBV5.0), dib_v5(BI_BITFIELDS, [10, 20, 30, 0]))]);
    assert_eq!(pasted_pixels()[3], 0);
}

/// For BI_RGB the masks mean nothing, whatever a header says in them.
#[test]
fn a_zero_alpha_rgb_dib_v5_is_opaque() {
    let _thread = PlatformThread::enter();
    place(&[(u32::from(CF_DIBV5.0), dib_v5(BI_RGB, [10, 20, 30, 0]))]);
    assert_eq!(pasted_pixels(), [10, 20, 30, 255]);
}

#[test]
fn a_dib_v5_keeps_its_alpha_on_paste() {
    let _thread = PlatformThread::enter();
    assert_eq!(copy(png_copy(sample_png())), Copied::Done);
    let dib = fetch(u32::from(CF_DIBV5.0));
    place(&[(u32::from(CF_DIBV5.0), dib)]);
    assert_eq!(pasted_pixels(), sample_pixels().bgra);
}

#[test]
fn a_paletted_dib_pastes() {
    let _thread = PlatformThread::enter();
    place(&[(
        u32::from(CF_DIB.0),
        dib(1, 8, BI_RGB, 2, &[1, 2, 3, 0, 40, 50, 60, 0, 1, 0, 0, 0]),
    )]);
    assert_eq!(pasted_pixels(), [40, 50, 60, 255]);
}

#[test]
fn bitfield_masks_after_a_small_header_are_skipped() {
    let _thread = PlatformThread::enter();
    place(&[(
        u32::from(CF_DIB.0),
        dib(
            1,
            32,
            BI_BITFIELDS,
            0,
            &[0, 0, 255, 0, 0, 255, 0, 0, 255, 0, 0, 0, 10, 20, 30, 0],
        ),
    )]);
    assert_eq!(pasted_pixels(), [10, 20, 30, 255]);
}

#[test]
fn a_png_wins_over_a_corrupt_gif() {
    let _thread = PlatformThread::enter();
    place(&[
        (registered("PNG"), sample_png()),
        (registered("GIF"), vec![1, 2, 3]),
    ]);
    assert_eq!(pasted_image().1, "image/png");
}

#[test]
fn a_jpeg_pastes_as_it_is_rather_than_its_dib() {
    let _thread = PlatformThread::enter();
    // Eight by eight red pixels.
    let jpeg =
        b"\xff\xd8\xff\xe0\x00\x10\x4a\x46\x49\x46\x00\x01\x02\x00\x00\x01\x00\x01\x00\x00\xff\xdb\
\x00\x43\x00\x08\x14\x14\x17\x14\x17\x1b\x1b\x1b\x1b\x1b\x1b\x20\x1e\x20\x21\x21\x21\x20\
\x20\x20\x20\x21\x21\x21\x24\x24\x24\x2a\x2a\x2a\x24\x24\x24\x21\x21\x24\x24\x28\x28\x2a\
\x2a\x2e\x2f\x2e\x2b\x2b\x2a\x2b\x2f\x2f\x32\x32\x32\x3c\x3c\x39\x39\x46\x46\x48\x56\x56\
\x67\xff\xc4\x00\x4d\x00\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\
\x00\x06\x01\x01\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x05\x07\
\x10\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x11\x01\x00\x00\
\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\xff\xc0\x00\x11\x08\x00\x08\x00\
\x08\x03\x01\x12\x00\x02\x12\x00\x03\x12\x00\xff\xda\x00\x0c\x03\x01\x00\x02\x11\x03\x11\
\x00\x3f\x00\x8f\x10\x86\xaa\x3f\xff\xd9"
            .to_vec();
    place(&[
        (u32::from(CF_DIB.0), dib(1, 24, BI_RGB, 0, &[10, 20, 30, 0])),
        (registered("JFIF"), jpeg.clone()),
    ]);
    let (bytes, mime_type) = pasted_image();
    assert_eq!(mime_type, "image/jpeg");
    check(bytes.starts_with(&jpeg), "the JPEG pastes as it is");
}

#[test]
fn a_gif_pastes_as_it_is() {
    let _thread = PlatformThread::enter();
    // The smallest GIF: one transparent pixel.
    let gif = b"GIF89a\x01\x00\x01\x00\x80\x00\x00\x00\x00\x00\xff\xff\xff\x21\xf9\x04\x01\x00\x00\x00\x00\x2c\x00\x00\x00\x00\x01\x00\x01\x00\x00\x02\x02\x44\x01\x00\x3b".to_vec();
    place(&[(registered("GIF"), gif.clone())]);
    let (bytes, mime_type) = pasted_image();
    assert_eq!(mime_type, "image/gif");
    check(bytes.starts_with(&gif), "the GIF pastes as it is");
}

#[test]
fn a_corrupt_png_falls_back_to_the_dib() {
    let _thread = PlatformThread::enter();
    place(&[
        (registered("PNG"), vec![1, 2, 3]),
        (u32::from(CF_DIB.0), dib(1, 24, BI_RGB, 0, &[10, 20, 30, 0])),
    ]);
    assert_eq!(pasted_pixels(), [10, 20, 30, 255]);
}

/// What apps copying with .NET's `Clipboard.SetImage` offer WinRT: a bitmap
/// and nothing else.
#[test]
fn a_lone_bitmap_pastes_as_png() {
    use windows::ApplicationModel::DataTransfer::{Clipboard, DataPackage};
    use windows::Storage::Streams::RandomAccessStreamReference;
    let _thread = PlatformThread::enter();
    let bmp = super::dib::as_bmp_file(&dib(1, 24, BI_RGB, 0, &[10, 20, 30, 0]))
        .unwrap_or_else(|| panic!("the DIB makes a BMP file"));
    let package = DataPackage::new().unwrap_or_else(|error| panic!("DataPackage: {error}"));
    let stream = super::memory_stream(&bmp).unwrap_or_else(|error| panic!("stream: {error}"));
    package
        .SetBitmap(
            &RandomAccessStreamReference::CreateFromStream(&stream)
                .unwrap_or_else(|error| panic!("stream reference: {error}")),
        )
        .unwrap_or_else(|error| panic!("SetBitmap: {error}"));
    Clipboard::SetContent(&package).unwrap_or_else(|error| panic!("SetContent: {error}"));
    assert_eq!(pasted_pixels(), [10, 20, 30, 255]);
}

#[test]
fn a_truncated_png_is_not_an_image() {
    let _thread = PlatformThread::enter();
    let mut png = sample_png();
    png.truncate(png.len() / 2);
    place(&[(registered("PNG"), png)]);
    assert_eq!(paste(), Paste::ImageError(ImageError::Undecodable));
}

#[test]
fn a_header_pointing_past_the_data_is_not_an_image() {
    let _thread = PlatformThread::enter();
    place(&[(
        u32::from(CF_DIB.0),
        dib(1, 24, BI_RGB, 0x7FFF_FFFF, &[1, 2, 3, 0]),
    )]);
    assert_eq!(paste(), Paste::ImageError(ImageError::Undecodable));
}

#[test]
fn copied_files_become_paths() {
    let _thread = PlatformThread::enter();
    let directory = scratch_dir("copied-files");
    let image = directory.join("图片 #1.png");
    let text = directory.join("x%y.txt");
    for file in [&image, &text] {
        std::fs::write(file, b"x").unwrap_or_else(|error| panic!("writing {file:?}: {error}"));
    }
    place(&[(u32::from(CF_HDROP.0), file_drop(&[&image, &text]))]);
    assert_eq!(
        paste(),
        Paste::Files(vec![
            image.to_string_lossy().into_owned(),
            text.to_string_lossy().into_owned(),
        ])
    );
}

/// A file copied from a share keeps its UNC path; reached here through the
/// administrative share of the scratch directory's drive.
#[test]
fn a_file_on_a_share_becomes_its_unc_path() {
    let _thread = PlatformThread::enter();
    let directory = scratch_dir("share");
    let local = directory.join("共享 #1.txt");
    std::fs::write(&local, b"x").unwrap_or_else(|error| panic!("writing {local:?}: {error}"));
    let local = local.to_string_lossy().into_owned();
    let (drive, rest) = local
        .split_once(":\\")
        .unwrap_or_else(|| panic!("{local} starts with a drive"));
    let shared = std::path::PathBuf::from(format!("\\\\localhost\\{drive}$\\{rest}"));
    check(shared.exists(), "the administrative share is reachable");
    place(&[(u32::from(CF_HDROP.0), file_drop(&[&shared]))]);
    assert_eq!(
        paste(),
        Paste::Files(vec![shared.to_string_lossy().into_owned()])
    );
}

/// Explorer offers a thumbnail of a copied image file; the file is what was
/// meant.
#[test]
fn files_win_over_an_image() {
    let _thread = PlatformThread::enter();
    let directory = scratch_dir("files-and-image");
    let file = directory.join("1.png");
    std::fs::write(&file, sample_png()).unwrap_or_else(|error| panic!("writing {file:?}: {error}"));
    place(&[
        (u32::from(CF_HDROP.0), file_drop(&[&file])),
        (registered("PNG"), sample_png()),
    ]);
    assert_eq!(
        paste(),
        Paste::Files(vec![file.to_string_lossy().into_owned()])
    );
}

#[test]
fn text_is_left_to_flutter() {
    let _thread = PlatformThread::enter();
    let text: Vec<u8> = "hello\0"
        .encode_utf16()
        .flat_map(u16::to_le_bytes)
        .collect();
    place(&[(u32::from(CF_UNICODETEXT.0), text)]);
    assert_eq!(paste(), Paste::Nothing);
}

/// Another app holding the clipboard is tried once and given up on, without
/// waiting for it; once it lets go, the same calls go through.
#[test]
fn a_held_clipboard_is_left_alone() {
    let _thread = PlatformThread::enter();
    place(&[(registered("PNG"), sample_png())]);
    let (held, release) = (mpsc::channel(), mpsc::channel::<()>());
    let holder = std::thread::spawn(move || {
        // SAFETY: opened and closed on this thread.
        unsafe {
            OpenClipboard(None).unwrap_or_else(|error| panic!("OpenClipboard: {error}"));
            let _ = held.0.send(());
            let _ = release.1.recv();
            let _ = CloseClipboard();
        }
    });
    let _ = held.1.recv();
    let busy_copy = copy(png_copy(sample_png()));
    let busy_paste = paste();
    let _ = release.0.send(());
    let _ = holder.join();
    assert_eq!(busy_copy, Copied::Busy);
    assert_eq!(busy_paste, Paste::Nothing);
    assert_eq!(copy(png_copy(sample_png())), Copied::Done);
    assert_eq!(pasted_image().1, "image/png");
}
