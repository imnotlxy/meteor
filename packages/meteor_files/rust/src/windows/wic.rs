//! Decoding and encoding images with WIC, on threads that joined the
//! multithreaded apartment.

use windows::Win32::Foundation::E_FAIL;
use windows::Win32::Graphics::Imaging::{
    CLSID_WICImagingFactory, GUID_ContainerFormatPng, GUID_WICPixelFormat32bppBGRA,
    IWICImagingFactory, WICBitmapDitherTypeNone, WICBitmapEncoderNoCache,
    WICBitmapPaletteTypeCustom, WICDecodeMetadataCacheOnDemand,
};
use windows::Win32::System::Com::{
    CLSCTX_INPROC_SERVER, COINIT_MULTITHREADED, CoCreateInstance, CoInitializeEx, CoUninitialize,
    STATFLAG_NONAME, STREAM_SEEK_SET,
};
use windows::Win32::UI::Shell::SHCreateMemStream;
use windows_core::{Error, Result};

const BYTES_PER_PIXEL: usize = 4;

/// Top-down rows of 32-bit BGRA with straight alpha.
pub struct Pixels {
    pub width: u32,
    pub height: u32,
    pub bgra: Vec<u8>,
}

/// The multithreaded apartment, joined for as long as this lives.
pub struct Apartment(bool);

impl Apartment {
    pub fn join() -> Self {
        // SAFETY: balanced by `drop` on the same thread, which `Apartment`
        // cannot leave as it is not `Send`.
        Self(unsafe { CoInitializeEx(None, COINIT_MULTITHREADED) }.is_ok())
    }
}

impl Drop for Apartment {
    fn drop(&mut self) {
        if self.0 {
            // SAFETY: the matching `CoInitializeEx` succeeded on this thread.
            unsafe { CoUninitialize() };
        }
    }
}

fn factory() -> Result<IWICImagingFactory> {
    // SAFETY: plain COM activation.
    unsafe { CoCreateInstance(&CLSID_WICImagingFactory, None, CLSCTX_INPROC_SERVER) }
}

/// Decodes the first frame completely, so a truncated or corrupt image is
/// caught here rather than after it was sent.
pub fn decode(encoded: &[u8]) -> Option<Pixels> {
    decode_frame(encoded).ok()
}

fn decode_frame(encoded: &[u8]) -> Result<Pixels> {
    if encoded.is_empty() || u32::try_from(encoded.len()).is_err() {
        return Err(Error::from(E_FAIL));
    }
    let factory = factory()?;
    // SAFETY: WIC reads from `encoded` only while the stream lives, which
    // ends with this function.
    unsafe {
        let stream = factory.CreateStream()?;
        stream.InitializeFromMemory(encoded)?;
        let decoder = factory.CreateDecoderFromStream(
            &stream,
            std::ptr::null(),
            WICDecodeMetadataCacheOnDemand,
        )?;
        let frame = decoder.GetFrame(0)?;
        let converter = factory.CreateFormatConverter()?;
        converter.Initialize(
            &frame,
            &GUID_WICPixelFormat32bppBGRA,
            WICBitmapDitherTypeNone,
            None,
            0.0,
            WICBitmapPaletteTypeCustom,
        )?;
        let (mut width, mut height) = (0, 0);
        converter.GetSize(&mut width, &mut height)?;
        let stride = usize::try_from(width).map_err(|_| Error::from(E_FAIL))? * BYTES_PER_PIXEL;
        let size = stride
            .checked_mul(usize::try_from(height).map_err(|_| Error::from(E_FAIL))?)
            .filter(|&size| size > 0 && u32::try_from(size).is_ok())
            .ok_or_else(|| Error::from(E_FAIL))?;
        let mut bgra = vec![0; size];
        converter.CopyPixels(std::ptr::null(), stride as u32, &mut bgra)?;
        Ok(Pixels {
            width,
            height,
            bgra,
        })
    }
}

pub fn encode_png(pixels: &Pixels) -> Option<Vec<u8>> {
    encode(pixels).ok()
}

fn encode(pixels: &Pixels) -> Result<Vec<u8>> {
    let factory = factory()?;
    let stream = unsafe { SHCreateMemStream(None) }.ok_or_else(|| Error::from(E_FAIL))?;
    let stride = pixels.width * BYTES_PER_PIXEL as u32;
    // SAFETY: the encoder only reads `pixels` during `WritePixels`.
    unsafe {
        let encoder = factory.CreateEncoder(&GUID_ContainerFormatPng, std::ptr::null())?;
        encoder.Initialize(&stream, WICBitmapEncoderNoCache)?;
        let mut frame = None;
        encoder.CreateNewFrame(&mut frame, std::ptr::null_mut())?;
        let frame = frame.ok_or_else(|| Error::from(E_FAIL))?;
        frame.Initialize(None)?;
        frame.SetSize(pixels.width, pixels.height)?;
        let mut format = GUID_WICPixelFormat32bppBGRA;
        frame.SetPixelFormat(&mut format)?;
        if format != GUID_WICPixelFormat32bppBGRA {
            return Err(Error::from(E_FAIL));
        }
        frame.WritePixels(pixels.height, stride, &pixels.bgra)?;
        frame.Commit()?;
        encoder.Commit()?;

        let mut stat = Default::default();
        stream.Stat(&mut stat, STATFLAG_NONAME)?;
        let length = usize::try_from(stat.cbSize).map_err(|_| Error::from(E_FAIL))?;
        stream.Seek(0, STREAM_SEEK_SET, None)?;
        let mut png = vec![0; length];
        let mut read = 0;
        stream
            .Read(
                png.as_mut_ptr().cast(),
                u32::try_from(length).map_err(|_| Error::from(E_FAIL))?,
                Some(&mut read),
            )
            .ok()?;
        png.truncate(read as usize);
        Ok(png)
    }
}
