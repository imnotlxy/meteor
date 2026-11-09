//! Converting an image to PNG keeps its pixels but drops the metadata that
//! told viewers how to turn them, such as the EXIF or TIFF orientation of a
//! photo, so the conversion applies it to the pixels first.

use objc2::AllocAnyThread;
use objc2_app_kit::{NSBitmapImageFileType, NSBitmapImageRep};
use objc2_core_foundation::{CFBoolean, CFDictionary, CFNumber, CFRetained, CFString, CFType};
use objc2_core_graphics::CGImage;
use objc2_foundation::NSDictionary;
use objc2_image_io::{
    kCGImagePropertyPixelHeight, kCGImagePropertyPixelWidth,
    kCGImageSourceCreateThumbnailFromImageAlways, kCGImageSourceCreateThumbnailWithTransform,
    kCGImageSourceShouldCacheImmediately, kCGImageSourceThumbnailMaxPixelSize,
};

use super::image_source;

pub fn png(data: &[u8]) -> Option<Vec<u8>> {
    let image = upright(data)?;
    let representation = NSBitmapImageRep::initWithCGImage(NSBitmapImageRep::alloc(), &image);
    // SAFETY: no properties.
    let png = unsafe {
        representation
            .representationUsingType_properties(NSBitmapImageFileType::PNG, &NSDictionary::new())
    }?;
    Some(png.to_vec())
}

/// The first frame with its orientation applied, at full size.
fn upright(data: &[u8]) -> Option<CFRetained<CGImage>> {
    let source = image_source(data)?;
    // SAFETY: no options; the properties of an image are keyed by strings.
    let properties = unsafe { source.properties_at_index(0, None) }?;
    let properties = unsafe { properties.cast_unchecked::<CFString, CFType>() };
    // SAFETY: constants of the framework.
    let (width_key, height_key) =
        unsafe { (kCGImagePropertyPixelWidth, kCGImagePropertyPixelHeight) };
    let dimension = |key: &CFString| properties.get(key)?.downcast::<CFNumber>().ok()?.as_i64();
    let longest_side = CFNumber::new_i64(dimension(width_key)?.max(dimension(height_key)?));
    let yes = CFBoolean::new(true);
    // SAFETY: constants of the framework.
    let keys = unsafe {
        [
            kCGImageSourceCreateThumbnailFromImageAlways,
            kCGImageSourceCreateThumbnailWithTransform,
            kCGImageSourceThumbnailMaxPixelSize,
            kCGImageSourceShouldCacheImmediately,
        ]
    };
    let values: [&CFType; 4] = [yes, yes, &longest_side, yes];
    let options = CFDictionary::<CFString, CFType>::from_slices(&keys, &values);
    // SAFETY: each option has a value of the type it takes.
    unsafe { source.thumbnail_at_index(0, Some(options.as_opaque())) }
}
