//! The macOS pasteboard through AppKit's `NSPasteboard`.
//!
//! Dart calls [`copy`] and [`paste`] on the main thread, which Flutter runs
//! the root isolate on, and which is where the pasteboard is read and
//! written. Decoding and converting images happen on threads of their own,
//! which have no autorelease pool unless they make one, so each such job
//! runs in its own and hands only Rust data out of it.

#[cfg(test)]
mod tests;
mod upright;

use std::collections::HashSet;

use objc2::ClassType;
use objc2::rc::autoreleasepool;
use objc2::runtime::{AnyObject, ProtocolObject};
use objc2_app_kit::{
    NSBitmapImageRep, NSPasteboard, NSPasteboardItem, NSPasteboardURLReadingFileURLsOnlyKey,
};
use objc2_core_foundation::{CFBoolean, CFData, CFDictionary, CFRetained, CFString, CFType};
use objc2_core_graphics::CGImage;
use objc2_foundation::{NSArray, NSData, NSDictionary, NSNumber, NSString, NSURL};
use objc2_image_io::{CGImageSource, CGImageSourceStatus, kCGImageSourceShouldCacheImmediately};
use objc2_uniform_type_identifiers::{UTType, UTTypeImage};

use crate::clipboard::{Copied, ImageError, ImageToCopy, Paste};

const PNG: &str = "public.png";
const TIFF: &str = "public.tiff";

/// Sent as they are; the other bitmap formats are converted to PNG.
const SENT_AS_IS: [(&str, &str); 4] = [
    (PNG, "image/png"),
    ("public.jpeg", "image/jpeg"),
    ("com.compuserve.gif", "image/gif"),
    ("org.webmproject.webp", "image/webp"),
];

/// Bitmaps only: a PDF or EPS is what apps put next to copied text or cells,
/// not an image to send.
const CONVERTED: [&str; 3] = [TIFF, "public.heic", "com.microsoft.bmp"];

/// What a copy puts on the pasteboard, as one item: the original first, so
/// that apps that take it, e.g. an animated GIF, get it as it was sent, then
/// PNG and the TIFF that older Cocoa apps read.
pub struct PreparedCopy {
    representations: Vec<(String, Vec<u8>)>,
}

/// `None` when the PNG does not decode. Called off the main thread.
pub fn prepare_copy(image: ImageToCopy) -> Option<PreparedCopy> {
    autoreleasepool(|_| prepared(image))
}

fn prepared(image: ImageToCopy) -> Option<PreparedCopy> {
    let tiff = NSBitmapImageRep::imageRepWithData(&NSData::with_bytes(&image.png))?
        .TIFFRepresentation()?
        .to_vec();
    let mut representations = Vec::new();
    if let Some(original_type) = image.original_mime_type.as_deref().and_then(original_type)
        && !image.original.is_empty()
    {
        representations.push((original_type, image.original));
    }
    representations.push((PNG.to_owned(), image.png));
    representations.push((TIFF.to_owned(), tiff));
    Some(PreparedCopy { representations })
}

fn original_type(mime_type: &str) -> Option<String> {
    if mime_type == "image/png" {
        return None;
    }
    let original_type = UTType::typeWithMIMEType(&NSString::from_str(mime_type))?;
    // SAFETY: a constant of the framework.
    let image = unsafe { UTTypeImage };
    original_type
        .conformsToType(image)
        .then(|| original_type.identifier().to_string())
}

pub fn copy(prepared: PreparedCopy) -> Copied {
    copy_to(&NSPasteboard::generalPasteboard(), prepared)
}

fn copy_to(pasteboard: &NSPasteboard, prepared: PreparedCopy) -> Copied {
    let item = NSPasteboardItem::new();
    for (representation_type, data) in prepared.representations {
        item.setData_forType(
            &NSData::from_vec(data),
            &NSString::from_str(&representation_type),
        );
    }
    pasteboard.clearContents();
    let items = NSArray::from_retained_slice(&[ProtocolObject::from_retained(item)]);
    if pasteboard.writeObjects(&items) {
        Copied::Done
    } else {
        Copied::Failed
    }
}

/// What a paste found, read on the main thread; converting it can then
/// happen elsewhere.
#[derive(Debug, PartialEq, Eq)]
enum Offer {
    Nothing,
    Files(Vec<String>),
    /// Each format the image came in, best first, with its data, which is
    /// `None` when the source sent none.
    Image(Vec<(&'static str, Option<Vec<u8>>)>),
}

pub fn paste(reply: impl FnOnce(Paste) + Send + 'static) {
    match offer(&NSPasteboard::generalPasteboard()) {
        Offer::Nothing => reply(Paste::Nothing),
        Offer::Files(paths) => reply(Paste::Files(paths)),
        Offer::Image(candidates) => {
            std::thread::spawn(move || reply(autoreleasepool(|_| image(candidates))));
        }
    }
}

/// Copied files win: Finder puts each file's icon next to it. Then an image;
/// with neither the paste stays text, which Flutter's own clipboard handles.
fn offer(pasteboard: &NSPasteboard) -> Offer {
    let paths = file_paths(pasteboard);
    if !paths.is_empty() {
        return Offer::Files(paths);
    }
    let available: HashSet<String> = pasteboard
        .types()
        .map(|types| {
            types
                .iter()
                .map(|available| available.to_string())
                .collect()
        })
        .unwrap_or_default();
    let candidates: Vec<_> = SENT_AS_IS
        .iter()
        .map(|(candidate, _)| *candidate)
        .chain(CONVERTED)
        .filter(|candidate| available.contains(*candidate))
        .map(|candidate| {
            let data = pasteboard.dataForType(&NSString::from_str(candidate));
            (candidate, data.map(|data| data.to_vec()))
        })
        .collect();
    if candidates.is_empty() {
        Offer::Nothing
    } else {
        Offer::Image(candidates)
    }
}

fn file_paths(pasteboard: &NSPasteboard) -> Vec<String> {
    let classes = NSArray::from_slice(&[NSURL::class()]);
    let file_urls_only = NSNumber::new_bool(true);
    // SAFETY: a constant of the framework.
    let key = unsafe { NSPasteboardURLReadingFileURLsOnlyKey };
    let options = NSDictionary::<NSString, AnyObject>::from_slices(&[key], &[&*file_urls_only]);
    // SAFETY: asks for `NSURL`s, with the option that takes a boolean.
    let Some(urls) =
        (unsafe { pasteboard.readObjectsForClasses_options(&classes, Some(&options)) })
    else {
        return Vec::new();
    };
    urls.iter()
        .filter_map(|url| url.downcast::<NSURL>().ok())
        .filter_map(|url| url.path())
        .map(|path| path.to_string())
        .filter(|path| !path.is_empty())
        .collect()
}

/// The first format that yields a whole image. An image none of its formats
/// yield is reported, so the paste does not quietly turn into whatever text
/// came with it.
fn image(candidates: Vec<(&'static str, Option<Vec<u8>>)>) -> Paste {
    let mut error = ImageError::Unreadable;
    for (candidate, data) in candidates {
        let Some(data) = data.filter(|data| !data.is_empty()) else {
            error = ImageError::Unreadable;
            continue;
        };
        if !decodes(&data) {
            error = ImageError::Undecodable;
            continue;
        }
        if let Some((_, mime_type)) = SENT_AS_IS.iter().find(|(sent, _)| *sent == candidate) {
            return Paste::Image {
                bytes: data,
                mime_type,
            };
        }
        match upright::png(&data) {
            Some(png) => {
                return Paste::Image {
                    bytes: png,
                    mime_type: "image/png",
                };
            }
            None => error = ImageError::Unencodable,
        }
    }
    Paste::ImageError(error)
}

fn image_source(data: &[u8]) -> Option<CFRetained<CGImageSource>> {
    // SAFETY: no options.
    unsafe { CGImageSource::with_data(&CFData::from_bytes(data), None) }
}

/// Decodes the first frame completely, so a truncated or corrupt image is
/// caught here rather than after it was sent.
fn decodes(data: &[u8]) -> bool {
    let Some(source) = image_source(data) else {
        return false;
    };
    // SAFETY: plain queries of a valid source.
    let complete = unsafe {
        source.count() > 0 && source.status_at_index(0) == CGImageSourceStatus::StatusComplete
    };
    if !complete {
        return false;
    }
    // SAFETY: a constant of the framework.
    let key = unsafe { kCGImageSourceShouldCacheImmediately };
    let options = CFDictionary::<CFString, CFType>::from_slices(&[key], &[CFBoolean::new(true)]);
    // SAFETY: the option takes a boolean.
    let image: Option<CFRetained<CGImage>> =
        unsafe { source.image_at_index(0, Some(options.as_opaque())) };
    image.is_some()
}
