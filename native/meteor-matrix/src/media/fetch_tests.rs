use super::{DownloadError, write_chunks};
use crate::media::transfers::TransferError;
use futures_util::stream;
use meteor_dto::TransferFailure;
use std::{
    io,
    pin::Pin,
    task::{Context, Poll},
};
use tokio::io::AsyncWrite;

/// Takes writes in and only has them once flushed, as a `tokio::fs::File`
/// whose writes are still in the background.
#[derive(Default)]
struct BackgroundWrites {
    in_flight: Vec<u8>,
    landed: Vec<u8>,
}

impl AsyncWrite for BackgroundWrites {
    fn poll_write(
        mut self: Pin<&mut Self>,
        _: &mut Context<'_>,
        bytes: &[u8],
    ) -> Poll<io::Result<usize>> {
        self.in_flight.extend_from_slice(bytes);
        Poll::Ready(Ok(bytes.len()))
    }

    fn poll_flush(mut self: Pin<&mut Self>, _: &mut Context<'_>) -> Poll<io::Result<()>> {
        let in_flight = std::mem::take(&mut self.in_flight);
        self.landed.extend(in_flight);
        Poll::Ready(Ok(()))
    }

    fn poll_shutdown(self: Pin<&mut Self>, _: &mut Context<'_>) -> Poll<io::Result<()>> {
        Poll::Ready(Ok(()))
    }
}

#[tokio::test]
async fn all_writes_are_in_when_the_connection_breaks_off() {
    let mut file = BackgroundWrites::default();
    let chunks = stream::iter([
        Ok(bytes::Bytes::from_static(b"got")),
        Err(TransferError::new(TransferFailure::Network, "cut")),
    ]);

    let outcome = write_chunks(&mut file, chunks, |_| Ok(())).await;

    assert!(matches!(outcome, Err(DownloadError::Failed(_))));
    assert_eq!(file.landed, b"got");
}

#[tokio::test]
async fn all_writes_are_in_when_the_download_is_stopped() {
    let mut file = BackgroundWrites::default();
    let chunks = stream::iter([Ok(bytes::Bytes::from_static(b"got"))]);

    let outcome = write_chunks(&mut file, chunks, |_| Err(DownloadError::Stopped)).await;

    assert!(matches!(outcome, Err(DownloadError::Stopped)));
    assert_eq!(file.landed, b"got");
}

mod avatars {
    use super::super::{
        AVATAR_MAX_BYTES, AVATAR_MAX_PIXELS, HOLDING_A_FETCHED_AVATAR, thumbnail_bytes,
        thumbnail_once,
    };
    use crate::media::test_server::{BodyEnd, Content, HeldBody, Rig, write_pattern_file};
    use crate::{crypto::pause, media::memory_budget::IMAGE_MEMORY};
    use image::{ImageFormat, Rgb, RgbImage};
    use ruma::OwnedMxcUri;
    use std::{io::Cursor, sync::Arc};

    fn face() -> OwnedMxcUri {
        OwnedMxcUri::from("mxc://localhost/face")
    }

    fn png(width: u32, height: u32) -> Vec<u8> {
        let picture = RgbImage::from_pixel(width, height, Rgb([200, 30, 30]));
        let mut bytes = Cursor::new(Vec::new());
        if let Err(error) = picture.write_to(&mut bytes, ImageFormat::Png) {
            panic!("{error}");
        }
        bytes.into_inner()
    }

    #[tokio::test]
    async fn an_avatar_said_to_be_too_large_is_not_downloaded() {
        let rig = Rig::start("avatar-declared-too-large").await;
        let large = rig.path("large");
        write_pattern_file(&large, AVATAR_MAX_BYTES as usize + 1);
        rig.server.serve("face", Content::File(large));
        let held = Arc::new(HeldBody::default());
        rig.server
            .end_next_body("face", BodyEnd::HoldAt(0, held.clone()));

        let fetched = thumbnail_bytes(&rig.media.inner.net, &face(), 128).await;

        assert_eq!(fetched, None);
        held.until_hung_up().await;
    }

    #[tokio::test]
    async fn an_avatar_holds_its_share_of_what_images_take_until_it_is_checked() {
        let rig = Rig::start("avatar-budget").await;
        let picture = png(64, 64);
        let size = picture.len() as u64;
        rig.server.serve("face", Content::bytes(picture.clone()));
        let free = IMAGE_MEMORY.available();
        let holding = pause::arm(HOLDING_A_FETCHED_AVATAR);

        let looked = async {
            holding.until_arrived().await;
            let held = free - IMAGE_MEMORY.available();
            holding.release();
            held
        };
        let net = &rig.media.inner.net;
        let face = face();
        let (fetched, held) = tokio::join!(thumbnail_once(net, &face, 128), looked);

        assert_eq!(fetched, Ok(picture));
        assert_eq!(held, size.div_ceil(1024) * 1024);
        assert_eq!(IMAGE_MEMORY.available(), free);
    }

    /// Notifications fetch avatars in a process of their own, which on some
    /// platforms has only a few dozen megabytes to spend.
    #[cfg(target_os = "linux")]
    #[tokio::test]
    async fn an_avatar_of_unknown_length_is_cut_off_at_its_limit() {
        use crate::media::heap_peak::{peak_growth, start_measuring};
        const NOISE: usize = 1 << 20;
        let rig = Rig::start("avatar-unsized").await;
        rig.server.send_no_length();
        let endless = rig.path("endless");
        write_pattern_file(&endless, 64 << 20);
        rig.server.serve("face", Content::File(endless));

        let start = start_measuring();
        let fetched = thumbnail_bytes(&rig.media.inner.net, &face(), 128).await;
        let once = thumbnail_once(&rig.media.inner.net, &face(), 128).await;
        let added = peak_growth(start);

        assert_eq!(fetched, None);
        assert!(once.is_err());
        assert!(
            added < AVATAR_MAX_BYTES as usize + NOISE,
            "the heap grew by {added} bytes"
        );
    }

    #[tokio::test]
    async fn an_avatar_of_too_many_pixels_is_dropped() {
        let rig = Rig::start("avatar-too-many-pixels").await;
        let side = (AVATAR_MAX_PIXELS as f64).sqrt() as u32;
        rig.server
            .serve("face", Content::bytes(png(side + 1, side)));
        rig.server.serve("small", Content::bytes(png(side, side)));
        let net = &rig.media.inner.net;

        let refused = thumbnail_bytes(net, &face(), 128).await;
        let refused_once = thumbnail_once(net, &face(), 128).await;
        let small = OwnedMxcUri::from("mxc://localhost/small");
        let kept = thumbnail_bytes(net, &small, 128).await;

        assert_eq!(refused, None);
        assert!(refused_once.is_err());
        assert_eq!(kept, Some(png(side, side)));
    }
}
