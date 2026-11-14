use super::{DownloadError, Unbounded, write_chunks};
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

#[tokio::test(crate = "crate::testing::scoped")]
async fn all_writes_are_in_when_the_connection_breaks_off() {
    let mut file = BackgroundWrites::default();
    let chunks = stream::iter([
        Ok(bytes::Bytes::from_static(b"got")),
        Err(TransferError::new(TransferFailure::Network, "cut")),
    ]);

    let outcome = write_chunks(&mut file, chunks, 0, None, &mut Unbounded, |_| Ok(())).await;

    assert!(matches!(outcome, Err(DownloadError::Failed(_))));
    assert_eq!(file.landed, b"got");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn all_writes_are_in_when_the_download_is_stopped() {
    let mut file = BackgroundWrites::default();
    let chunks = stream::iter([Ok(bytes::Bytes::from_static(b"got"))]);

    let outcome = write_chunks(&mut file, chunks, 0, None, &mut Unbounded, |_| {
        Err(DownloadError::Stopped)
    })
    .await;

    assert!(matches!(outcome, Err(DownloadError::Stopped)));
    assert_eq!(file.landed, b"got");
}
