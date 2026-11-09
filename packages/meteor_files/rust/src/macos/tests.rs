//! Checks the pasteboard code against images ImageIO writes, the way a
//! camera or another app would, on a pasteboard of the test's own rather
//! than the one the user copies to.

use meteor_net::testing::scratch_dir;
use objc2::rc::Retained;
use objc2::runtime::ProtocolObject;
use objc2_app_kit::{NSBitmapImageRep, NSColorSpace, NSPasteboard, NSPasteboardItem};
use objc2_core_foundation::{CFDictionary, CFMutableData, CFNumber, CFRetained, CFString, CFType};
use objc2_core_graphics::{
    CGBitmapInfo, CGColorRenderingIntent, CGColorSpace, CGDataProvider, CGImage, CGImageAlphaInfo,
    kCGColorSpaceSRGB,
};
use objc2_foundation::{NSArray, NSData, NSString, NSURL};
use objc2_image_io::{CGImageDestination, kCGImagePropertyOrientation};

use super::{Offer, copy_to, image, offer, prepare_copy, upright};
use crate::clipboard::{Copied, ImageError, ImageToCopy, Paste};

const BLOCK: usize = 16;

/// A pasteboard nobody else uses, released when the test ends.
struct TestPasteboard(Retained<NSPasteboard>);

impl TestPasteboard {
    fn new() -> Self {
        Self(NSPasteboard::pasteboardWithUniqueName())
    }

    /// One item with each of [representations], as apps copy.
    fn place(&self, representations: &[(&str, &[u8])]) {
        let item = NSPasteboardItem::new();
        for (representation_type, data) in representations {
            item.setData_forType(
                &NSData::with_bytes(data),
                &NSString::from_str(representation_type),
            );
        }
        self.0.clearContents();
        let items = NSArray::from_retained_slice(&[ProtocolObject::from_retained(item)]);
        assert!(self.0.writeObjects(&items), "the pasteboard took the item");
    }

    fn paste(&self) -> Paste {
        match offer(&self.0) {
            Offer::Nothing => Paste::Nothing,
            Offer::Files(paths) => Paste::Files(paths),
            Offer::Image(candidates) => image(candidates),
        }
    }

    fn data(&self, representation_type: &str) -> Option<Vec<u8>> {
        self.0
            .dataForType(&NSString::from_str(representation_type))
            .map(|data| data.to_vec())
    }
}

impl Drop for TestPasteboard {
    fn drop(&mut self) {
        // SAFETY: `-[NSPasteboard releaseGlobally]` takes nothing and
        // returns nothing; the bindings leave it out.
        let () = unsafe { objc2::msg_send![&*self.0, releaseGlobally] };
    }
}

/// A red square beside a blue one, stored as [type_identifier] with
/// [orientation].
fn stored_image(type_identifier: &str, orientation: i64) -> Vec<u8> {
    stored_squares(&["rb"], type_identifier, orientation)
}

/// Rows of red and blue squares, written as 'r' and 'b', stored as
/// [type_identifier] with [orientation]. Squares rather than pixels, since
/// HEIC blurs colours across a few pixels.
fn stored_squares(rows: &[&str], type_identifier: &str, orientation: i64) -> Vec<u8> {
    let columns = rows[0].len();
    let mut pixels = Vec::new();
    for row in rows {
        for _ in 0..BLOCK {
            for square in row.chars() {
                for _ in 0..BLOCK {
                    pixels.extend_from_slice(if square == 'r' {
                        &[255, 0, 0, 255]
                    } else {
                        &[0, 0, 255, 255]
                    });
                }
            }
        }
    }
    let provider =
        CGDataProvider::with_cf_data(Some(&objc2_core_foundation::CFData::from_bytes(&pixels)))
            .unwrap_or_else(|| panic!("a data provider"));
    // SAFETY: a constant of the framework.
    let space = CGColorSpace::with_name(Some(unsafe { kCGColorSpaceSRGB }))
        .unwrap_or_else(|| panic!("the sRGB colour space"));
    // SAFETY: the sizes describe `pixels`.
    let image: CFRetained<CGImage> = unsafe {
        CGImage::new(
            columns * BLOCK,
            rows.len() * BLOCK,
            8,
            32,
            4 * columns * BLOCK,
            Some(&space),
            CGBitmapInfo(CGImageAlphaInfo::PremultipliedLast.0),
            Some(&provider),
            std::ptr::null(),
            false,
            CGColorRenderingIntent::RenderingIntentDefault,
        )
    }
    .unwrap_or_else(|| panic!("an image"));
    let data = CFMutableData::new(None, 0).unwrap_or_else(|| panic!("a buffer"));
    // SAFETY: no options; the properties have values of the types they take.
    unsafe {
        let destination =
            CGImageDestination::with_data(&data, &CFString::from_str(type_identifier), 1, None)
                .unwrap_or_else(|| panic!("a destination for {type_identifier}"));
        let orientation = CFNumber::new_i64(orientation);
        let properties = CFDictionary::<CFString, CFType>::from_slices(
            &[kCGImagePropertyOrientation],
            &[&orientation],
        );
        destination.add_image(&image, Some(properties.as_opaque()));
        assert!(destination.finalize(), "{type_identifier} written");
    }
    data.to_vec()
}

/// The size in squares, and the colour at the centre of each square, top to
/// bottom and left to right, as 'r', 'b' or '?' for neither.
fn squares(png: &[u8]) -> (isize, isize, String) {
    let representation = NSBitmapImageRep::imageRepWithData(&NSData::with_bytes(png))
        .unwrap_or_else(|| panic!("the PNG decodes"));
    let block = BLOCK as isize;
    let columns = representation.pixelsWide() / block;
    let rows = representation.pixelsHigh() / block;
    let mut colours = String::new();
    for row in 0..rows {
        for column in 0..columns {
            let colour = representation
                .colorAtX_y(column * block + block / 2, row * block + block / 2)
                .and_then(|colour| colour.colorUsingColorSpace(&NSColorSpace::sRGBColorSpace()))
                .unwrap_or_else(|| panic!("a colour"));
            // Lossy formats shift colours a little, so only which one
            // dominates counts.
            let (red, blue) = (colour.redComponent(), colour.blueComponent());
            colours.push(if red > blue + 0.3 {
                'r'
            } else if blue > red + 0.3 {
                'b'
            } else {
                '?'
            });
        }
    }
    (columns, rows, colours)
}

fn png_of(type_identifier: &str, orientation: i64) -> Vec<u8> {
    upright::png(&stored_image(type_identifier, orientation))
        .unwrap_or_else(|| panic!("{type_identifier} converts"))
}

/// Orientation 6: the stored rows are the visual columns, read from the
/// right, so the square stored first ends up on top.
#[test]
fn a_turned_tiff_is_converted_upright() {
    assert_eq!(squares(&png_of("public.tiff", 6)), (1, 2, "rb".to_owned()));
}

#[test]
fn a_turned_heic_is_converted_upright() {
    assert_eq!(squares(&png_of("public.heic", 6)), (1, 2, "rb".to_owned()));
}

/// Three squares wide and two high with red top left, stored mirrored: the
/// red square shows where each orientation puts the stored corner.
fn mirrored(type_identifier: &str, orientation: i64) -> (isize, isize, String) {
    let stored = stored_squares(&["rbb", "bbb"], type_identifier, orientation);
    squares(&upright::png(&stored).unwrap_or_else(|| panic!("{type_identifier} converts")))
}

/// Orientation 2 mirrors left and right.
#[test]
fn a_mirrored_tiff_is_flipped_back() {
    assert_eq!(mirrored("public.tiff", 2), (3, 2, "bbrbbb".to_owned()));
}

/// Orientation 5 mirrors along the diagonal through the stored first pixel.
#[test]
fn a_transposed_tiff_is_flipped_back() {
    assert_eq!(mirrored("public.tiff", 5), (2, 3, "rbbbbb".to_owned()));
}

/// Orientation 7 mirrors along the other diagonal.
#[test]
fn a_transversed_heic_is_flipped_back() {
    assert_eq!(mirrored("public.heic", 7), (2, 3, "bbbbbr".to_owned()));
}

#[test]
fn an_upright_image_keeps_its_shape() {
    assert_eq!(squares(&png_of("public.tiff", 1)), (2, 1, "rb".to_owned()));
}

#[test]
fn garbage_does_not_convert() {
    assert_eq!(upright::png(&[1, 2, 3]), None);
}

fn sample_png() -> Vec<u8> {
    stored_image("public.png", 1)
}

fn png_copy(png: Vec<u8>) -> ImageToCopy {
    ImageToCopy {
        png,
        original: Vec::new(),
        original_mime_type: None,
    }
}

fn copy(pasteboard: &TestPasteboard, image: ImageToCopy) -> Copied {
    copy_to(
        &pasteboard.0,
        prepare_copy(image).unwrap_or_else(|| panic!("the copy was prepared")),
    )
}

/// The types offered, without the legacy names the pasteboard adds for
/// some of them.
fn types(pasteboard: &TestPasteboard) -> Vec<String> {
    pasteboard
        .0
        .types()
        .map(|types| {
            types
                .iter()
                .map(|available| available.to_string())
                .collect::<Vec<_>>()
        })
        .unwrap_or_default()
        .into_iter()
        .filter(|available| !available.contains(' '))
        .collect()
}

#[test]
fn copying_offers_png_and_tiff() {
    let pasteboard = TestPasteboard::new();
    let png = sample_png();
    assert_eq!(copy(&pasteboard, png_copy(png.clone())), Copied::Done);
    assert_eq!(types(&pasteboard), ["public.png", "public.tiff"]);
    assert_eq!(pasteboard.data("public.png"), Some(png));
    let tiff = pasteboard
        .data("public.tiff")
        .unwrap_or_else(|| panic!("a TIFF"));
    assert!(super::decodes(&tiff), "the TIFF decodes");
}

#[test]
fn an_original_goes_first_in_its_own_type() {
    let pasteboard = TestPasteboard::new();
    let image = |mime_type: &str| ImageToCopy {
        png: sample_png(),
        original: vec![1, 2, 3],
        original_mime_type: Some(mime_type.to_owned()),
    };
    assert_eq!(copy(&pasteboard, image("image/gif")), Copied::Done);
    assert_eq!(
        types(&pasteboard),
        ["com.compuserve.gif", "public.png", "public.tiff"]
    );
    assert_eq!(pasteboard.data("com.compuserve.gif"), Some(vec![1, 2, 3]));
    assert_eq!(copy(&pasteboard, image("image/png")), Copied::Done);
    assert_eq!(types(&pasteboard), ["public.png", "public.tiff"]);
    assert_eq!(copy(&pasteboard, image("text/plain")), Copied::Done);
    assert_eq!(types(&pasteboard), ["public.png", "public.tiff"]);
}

#[test]
fn an_undecodable_png_is_not_copied() {
    assert!(prepare_copy(png_copy(vec![1, 2, 3])).is_none());
}

#[test]
fn what_was_copied_pastes_as_the_png() {
    let pasteboard = TestPasteboard::new();
    let png = sample_png();
    assert_eq!(copy(&pasteboard, png_copy(png.clone())), Copied::Done);
    assert_eq!(
        pasteboard.paste(),
        Paste::Image {
            bytes: png,
            mime_type: "image/png"
        }
    );
}

#[test]
fn a_png_wins_over_a_jpeg() {
    let pasteboard = TestPasteboard::new();
    let png = stored_image("public.png", 1);
    let jpeg = stored_image("public.jpeg", 1);
    pasteboard.place(&[("public.jpeg", &jpeg), ("public.png", &png)]);
    assert_eq!(
        pasteboard.paste(),
        Paste::Image {
            bytes: png,
            mime_type: "image/png"
        }
    );
}

#[test]
fn a_jpeg_pastes_as_it_is() {
    let pasteboard = TestPasteboard::new();
    let jpeg = stored_image("public.jpeg", 1);
    pasteboard.place(&[("public.jpeg", &jpeg)]);
    assert_eq!(
        pasteboard.paste(),
        Paste::Image {
            bytes: jpeg,
            mime_type: "image/jpeg"
        }
    );
}

#[test]
fn a_tiff_pastes_as_an_upright_png() {
    let pasteboard = TestPasteboard::new();
    pasteboard.place(&[("public.tiff", &stored_image("public.tiff", 6))]);
    let Paste::Image { bytes, mime_type } = pasteboard.paste() else {
        panic!("no image pasted");
    };
    assert_eq!(mime_type, "image/png");
    assert_eq!(squares(&bytes), (1, 2, "rb".to_owned()));
}

/// Apps copying text or cells put a PDF next to it.
#[test]
fn a_pdf_is_not_an_image() {
    let pasteboard = TestPasteboard::new();
    pasteboard.place(&[
        ("com.adobe.pdf", b"%PDF-1.4\n%%EOF\n"),
        ("public.utf8-plain-text", b"hello"),
    ]);
    assert_eq!(pasteboard.paste(), Paste::Nothing);
}

#[test]
fn text_is_left_to_flutter() {
    let pasteboard = TestPasteboard::new();
    pasteboard.place(&[("public.utf8-plain-text", b"hello")]);
    assert_eq!(pasteboard.paste(), Paste::Nothing);
}

#[test]
fn a_corrupt_png_falls_back_to_the_tiff() {
    let pasteboard = TestPasteboard::new();
    pasteboard.place(&[
        ("public.png", &[1, 2, 3]),
        ("public.tiff", &stored_image("public.tiff", 1)),
    ]);
    let Paste::Image { bytes, mime_type } = pasteboard.paste() else {
        panic!("no image pasted");
    };
    assert_eq!(mime_type, "image/png");
    assert_eq!(squares(&bytes), (2, 1, "rb".to_owned()));
}

#[test]
fn a_truncated_png_is_not_an_image() {
    let pasteboard = TestPasteboard::new();
    let mut png = sample_png();
    png.truncate(png.len() / 2);
    pasteboard.place(&[("public.png", &png)]);
    // The pasteboard also offers a TIFF it would make from the PNG, which
    // then fails to come.
    assert!(
        matches!(pasteboard.paste(), Paste::ImageError(_)),
        "a truncated PNG is reported"
    );
}

#[test]
fn an_empty_image_is_unreadable() {
    let pasteboard = TestPasteboard::new();
    pasteboard.place(&[("public.png", &[])]);
    assert_eq!(
        pasteboard.paste(),
        Paste::ImageError(ImageError::Unreadable)
    );
}

/// Finder puts each file's icon next to it; the file is what was meant.
#[test]
fn files_win_over_their_icons() {
    let pasteboard = TestPasteboard::new();
    let directory = scratch_dir("files-and-icons");
    let file = directory.join("笔记 #1.txt");
    std::fs::write(&file, b"x").unwrap_or_else(|error| panic!("writing {file:?}: {error}"));
    let url = NSURL::fileURLWithPath(&NSString::from_str(&file.to_string_lossy()));
    let item = NSPasteboardItem::new();
    let url_string = url
        .absoluteString()
        .unwrap_or_else(|| panic!("a URL string"));
    item.setString_forType(&url_string, &NSString::from_str("public.file-url"));
    item.setData_forType(
        &NSData::with_bytes(&stored_image("public.tiff", 1)),
        &NSString::from_str("public.tiff"),
    );
    pasteboard.0.clearContents();
    assert!(pasteboard.0.writeObjects(&NSArray::from_retained_slice(&[
        ProtocolObject::from_retained(item)
    ])));
    assert_eq!(
        pasteboard.paste(),
        Paste::Files(vec![file.to_string_lossy().into_owned()])
    );
}
