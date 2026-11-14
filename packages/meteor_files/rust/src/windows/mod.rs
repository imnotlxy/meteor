//! The Windows clipboard through WinRT's `Clipboard` and `DataPackage`.
//!
//! `Clipboard` is only to be used on the UI thread, which is where Dart calls
//! [`copy`] and [`paste`]: Flutter runs the root isolate on the platform
//! thread, whose apartment the runner made single-threaded. Decoding and
//! encoding happen on threads of their own, so a large image does not hold
//! up the UI.
//!
//! Every call tries once. While another app holds the clipboard, a copy fails
//! with `CLIPBRD_E_CANT_OPEN` and a paste finds the clipboard empty; there is
//! nothing to wait for, and neither does anything.

mod dib;
#[cfg(test)]
mod tests;
mod wic;

use windows::ApplicationModel::DataTransfer::{
    Clipboard, DataPackage, DataPackageOperation, DataPackageView, StandardDataFormats,
};
use windows::Storage::Streams::{DataReader, IRandomAccessStream, RandomAccessStreamReference};
use windows::Win32::Foundation::{
    CLIPBRD_E_CANT_CLOSE, CLIPBRD_E_CANT_EMPTY, CLIPBRD_E_CANT_OPEN, CLIPBRD_E_CANT_SET,
    E_OUTOFMEMORY,
};
use windows::Win32::System::WinRT::{BSOS_DEFAULT, CreateRandomAccessStreamOverStream};
use windows::Win32::UI::Shell::SHCreateMemStream;
use windows_core::{Error, HSTRING, Interface, Result};

use crate::clipboard::{Copied, ImageError, ImageToCopy, Paste};

/// The names apps register these encodings under; they are sent as they are.
const ENCODED_FORMATS: [(&str, &str); 3] = [
    ("PNG", "image/png"),
    ("JFIF", "image/jpeg"),
    ("GIF", "image/gif"),
];

/// What WinRT calls `CF_DIB` and `CF_DIBV5`.
const DIB: &str = "DeviceIndependentBitmap";
const DIB_V5: &str = "DeviceIndependentBitmapV5";

/// Whether [error] says another app held the clipboard.
fn is_busy(error: &Error) -> bool {
    [
        CLIPBRD_E_CANT_OPEN,
        CLIPBRD_E_CANT_EMPTY,
        CLIPBRD_E_CANT_SET,
        CLIPBRD_E_CANT_CLOSE,
    ]
    .contains(&error.code())
}

/// What a copy puts on the clipboard, made ready away from the platform
/// thread: the original encoding and PNG under the names apps look them up
/// by, a DIB flattened on white for apps without alpha, one with alpha for
/// those that read it, and a BMP for the bitmap of apps that only take
/// those.
pub struct PreparedCopy {
    encoded: Vec<(&'static str, Vec<u8>)>,
    opaque_dib: Vec<u8>,
    alpha_dib: Vec<u8>,
    opaque_bmp: Vec<u8>,
}

/// `None` when the PNG does not decode.
pub fn prepare_copy(image: ImageToCopy) -> Option<PreparedCopy> {
    let _apartment = wic::Apartment::join();
    let pixels = wic::decode(&image.png)?;
    let opaque_dib = dib::opaque(&pixels);
    let opaque_bmp = dib::as_bmp_file(&opaque_dib)?;
    let mut encoded = Vec::new();
    if let Some(format) = original_format(image.original_mime_type.as_deref())
        && !image.original.is_empty()
    {
        encoded.push((format, image.original));
    }
    encoded.push(("PNG", image.png));
    Some(PreparedCopy {
        encoded,
        alpha_dib: dib::with_alpha(&pixels),
        opaque_dib,
        opaque_bmp,
    })
}

pub fn copy(prepared: PreparedCopy) -> Copied {
    match put_on_clipboard(prepared) {
        Ok(()) => Copied::Done,
        Err(error) if is_busy(&error) => Copied::Busy,
        Err(_) => Copied::Failed,
    }
}

/// Flushed, so that what was copied stays on the clipboard after the app
/// quits.
///
/// The DIBs go under the names WinRT gives `CF_DIB` and `CF_DIBV5`: from a
/// bitmap alone it would derive both, as 32 bits with the alpha of the
/// image, but with no alpha mask, so apps without alpha would show black
/// where the image is transparent, and those with alpha could not tell. The
/// bitmap itself then only makes the `CF_BITMAP` apps like Paint read, which
/// the system would otherwise derive from the DIB with alpha.
fn put_on_clipboard(prepared: PreparedCopy) -> Result<()> {
    let package = DataPackage::new()?;
    package.SetRequestedOperation(DataPackageOperation::Copy)?;
    for (format, bytes) in &prepared.encoded {
        package.SetData(&HSTRING::from(*format), &memory_stream(bytes)?)?;
    }
    package.SetData(&HSTRING::from(DIB), &memory_stream(&prepared.opaque_dib)?)?;
    package.SetData(&HSTRING::from(DIB_V5), &memory_stream(&prepared.alpha_dib)?)?;
    package.SetBitmap(&RandomAccessStreamReference::CreateFromStream(
        &memory_stream(&prepared.opaque_bmp)?,
    )?)?;
    Clipboard::SetContent(&package)?;
    Clipboard::Flush()
}

/// The format apps know [mime_type] by, other than PNG.
fn original_format(mime_type: Option<&str>) -> Option<&'static str> {
    ENCODED_FORMATS
        .iter()
        .skip(1)
        .find(|(_, format_mime_type)| Some(*format_mime_type) == mime_type)
        .map(|(format, _)| *format)
}

/// A stream over a copy of [bytes] in memory, made without waiting on
/// anything, unlike `InMemoryRandomAccessStream`.
fn memory_stream(bytes: &[u8]) -> Result<IRandomAccessStream> {
    // SAFETY: the stream copies `bytes`.
    let stream =
        unsafe { SHCreateMemStream(Some(bytes)) }.ok_or_else(|| Error::from(E_OUTOFMEMORY))?;
    // SAFETY: wraps the stream, which it keeps alive.
    unsafe { CreateRandomAccessStreamOverStream(&stream, BSOS_DEFAULT) }
}

/// Takes the clipboard's content on the platform thread and reads it on a
/// thread of its own. The view hands what it reads over from the platform
/// thread, which keeps pumping messages meanwhile.
pub fn paste(reply: impl FnOnce(Paste) + Send + 'static) {
    let view = match Clipboard::GetContent() {
        Ok(view) => view,
        Err(_) => return reply(Paste::Nothing),
    };
    std::thread::spawn(move || {
        let _apartment = wic::Apartment::join();
        reply(attachment(&view).unwrap_or(Paste::Nothing));
    });
}

/// Copied files, then an image, in its own encoding, as a DIB or as a
/// bitmap. With neither the paste stays text, which Flutter's own clipboard
/// handles. While another app holds the clipboard the view comes out empty.
fn attachment(view: &DataPackageView) -> Result<Paste> {
    if view.Contains(&StandardDataFormats::StorageItems()?)? {
        let paths: Vec<String> = view
            .GetStorageItemsAsync()?
            .join()?
            .into_iter()
            .filter_map(|item| item.Path().ok())
            .map(|path| path.to_string_lossy())
            .filter(|path| !path.is_empty())
            .collect();
        if !paths.is_empty() {
            return Ok(Paste::Files(paths));
        }
    }
    let mut image_error = None;
    for (format, mime_type) in ENCODED_FORMATS {
        let Some(bytes) = offered_bytes(view, format, &mut image_error)? else {
            continue;
        };
        if wic::decode(&bytes).is_some() {
            return Ok(Paste::Image { bytes, mime_type });
        }
        image_error = Some(ImageError::Undecodable);
    }
    let mut offers_dib = false;
    for format in [DIB_V5, DIB] {
        offers_dib |= view.Contains(&HSTRING::from(format))?;
        let Some(dib) = offered_bytes(view, format, &mut image_error)? else {
            continue;
        };
        if format == DIB_V5 && !dib::declares_alpha(&dib) {
            continue;
        }
        if let Some(paste) = as_png(dib::as_bmp_file(&dib).as_deref(), &mut image_error) {
            return Ok(paste);
        }
    }
    // Apps that put only a bitmap on the clipboard, like those copying with
    // .NET's `Clipboard.SetImage`, have it offered to WinRT as nothing else.
    // Next to a DIB the bitmap is the system's rendering of that DIB, which
    // failed above.
    if !offers_dib && view.Contains(&StandardDataFormats::Bitmap()?)? {
        match bitmap_bytes(view) {
            Ok(bmp) if !bmp.is_empty() => {
                if let Some(paste) = as_png(Some(&bmp), &mut image_error) {
                    return Ok(paste);
                }
            }
            Err(error) if is_busy(&error) => return Err(error),
            _ => image_error = Some(ImageError::Unreadable),
        }
    }
    Ok(image_error.map_or(Paste::Nothing, Paste::ImageError))
}

/// The image in [encoded], which WIC reads, pasted as PNG.
fn as_png(encoded: Option<&[u8]>, image_error: &mut Option<ImageError>) -> Option<Paste> {
    let Some(pixels) = encoded.and_then(wic::decode) else {
        *image_error = Some(ImageError::Undecodable);
        return None;
    };
    match wic::encode_png(&pixels) {
        Some(bytes) => Some(Paste::Image {
            bytes,
            mime_type: "image/png",
        }),
        None => {
            *image_error = Some(ImageError::Unencodable);
            None
        }
    }
}

/// The bytes of [format] if the clipboard offers it. Data that cannot be
/// read is an image the source failed to send, unless another app took
/// the clipboard in between.
fn offered_bytes(
    view: &DataPackageView,
    format: &str,
    image_error: &mut Option<ImageError>,
) -> Result<Option<Vec<u8>>> {
    let format = HSTRING::from(format);
    if !view.Contains(&format)? {
        return Ok(None);
    }
    match data_bytes(view, &format) {
        Ok(bytes) if !bytes.is_empty() => Ok(Some(bytes)),
        Err(error) if is_busy(&error) => Err(error),
        _ => {
            *image_error = Some(ImageError::Unreadable);
            Ok(None)
        }
    }
}

/// For a format given by name WinRT hands over a stream of the clipboard's
/// bytes.
fn data_bytes(view: &DataPackageView, format: &HSTRING) -> Result<Vec<u8>> {
    stream_bytes(&view.GetDataAsync(format)?.join()?.cast()?)
}

/// The bitmap, which WinRT hands over encoded as a BMP file.
fn bitmap_bytes(view: &DataPackageView) -> Result<Vec<u8>> {
    let stream = view.GetBitmapAsync()?.join()?.OpenReadAsync()?.join()?;
    stream_bytes(&stream.cast()?)
}

fn stream_bytes(stream: &IRandomAccessStream) -> Result<Vec<u8>> {
    let length = u32::try_from(stream.Size()?).map_err(|_| Error::from(E_OUTOFMEMORY))?;
    let reader = DataReader::CreateDataReader(&stream.GetInputStreamAt(0)?)?;
    let loaded = reader.LoadAsync(length)?.join()?;
    let mut bytes = vec![0; loaded as usize];
    reader.ReadBytes(&mut bytes)?;
    Ok(bytes)
}
