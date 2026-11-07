//! Fetching media from the homeserver: which endpoint, and streaming the body
//! to a file, resuming what an earlier attempt left there. Decrypting comes
//! after that and streams too, so a file of any size passes through memory a
//! chunk at a time.

use super::{
    disk_cache::create_private_file,
    transfers::{Step, TransferError},
};
use http::{StatusCode, header};
use matrix_sdk_crypto::{AttachmentDecryptor, MediaEncryptionInfo};
use meteor_dto::{TransferFailure, TransferPhase};
use meteor_net::{Net, NetError, Retry};
use reqwest::{Response, Url};
use ruma::{
    MxcUri,
    api::{Metadata, client::authenticated_media::get_content},
    events::room::MediaSource,
};
use std::{
    fs::File,
    io::{BufReader, ErrorKind, Read, Write},
    path::Path,
};
use tokio::{io::AsyncWriteExt, time::Duration};

/// A download that receives nothing for this long has stalled.
pub(crate) const IDLE_TIMEOUT: Duration = Duration::from_secs(60);
/// Replaces the client's timeout, which would cut off any large body;
/// [`IDLE_TIMEOUT`] catches the stalled ones instead.
pub(crate) const NO_TIMEOUT: Duration = Duration::MAX;
pub(super) const COPY_CHUNK_SIZE: usize = 256 * 1024;

pub(super) enum DownloadError {
    /// Cancelled, or replaced by a retry: whoever stopped it reported that.
    Stopped,
    Failed(TransferError),
}

impl From<TransferError> for DownloadError {
    fn from(error: TransferError) -> Self {
        Self::Failed(error)
    }
}

/// What to ask the server for.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Copy {
    File,
    Thumbnail {
        width: u32,
        height: u32,
        animated: bool,
    },
}

pub(super) fn uri_of(source: &MediaSource) -> &MxcUri {
    match source {
        MediaSource::Plain(uri) => uri,
        MediaSource::Encrypted(file) => &file.url,
    }
}

/// The authenticated media endpoint when the server has it, or else the old
/// one, which servers that have the former may have turned off.
pub(super) async fn media_url(net: &Net, uri: &MxcUri, copy: Copy) -> Result<Url, TransferError> {
    let (server_name, media_id) = uri.parts().map_err(|error| {
        TransferError::new(
            TransferFailure::NotFound,
            format!("Invalid media address: {error}"),
        )
    })?;
    let versions = net
        .supported_versions()
        .await
        .map_err(|error| TransferError::from_net("Download failed", &error))?;
    let prefix: &[&str] = if get_content::v1::Request::PATH_BUILDER.is_supported(&versions) {
        &["_matrix", "client", "v1", "media"]
    } else {
        &["_matrix", "media", "v3"]
    };
    let action = match copy {
        Copy::File => "download",
        Copy::Thumbnail { .. } => "thumbnail",
    };
    let mut url = net.homeserver().clone();
    url.path_segments_mut()
        .map_err(|()| TransferError::new(TransferFailure::Invalid, "Invalid homeserver address"))?
        .pop_if_empty()
        .extend(prefix)
        .push(action)
        .push(server_name.as_str())
        .push(media_id);
    if let Copy::Thumbnail {
        width,
        height,
        animated,
    } = copy
    {
        let mut query = url.query_pairs_mut();
        query
            .append_pair("width", &width.to_string())
            .append_pair("height", &height.to_string())
            .append_pair("method", "scale");
        if animated {
            query.append_pair("animated", "true");
        }
    }
    Ok(url)
}

/// Compressed bodies are not what ranges count in.
fn get(client: &reqwest::Client, url: &Url, token: Option<&str>) -> reqwest::RequestBuilder {
    let request = client
        .get(url.clone())
        .timeout(NO_TIMEOUT)
        .header(header::ACCEPT_ENCODING, "identity");
    match token {
        Some(token) => request.bearer_auth(token),
        None => request,
    }
}

/// The part of a file an answer holds.
struct Body {
    response: Response,
    /// Where in the file it starts.
    offset: u64,
    /// The size of the whole file, if the answer says.
    total: Option<u64>,
}

/// Asks for what a file holding `held` bytes still lacks. A partial file ends
/// on a byte boundary of the body and media never changes under its address,
/// so whatever the server sends from there on fits; a server that can't sends
/// the whole file instead, which replaces what is there.
async fn open(net: &Net, url: &Url, held: u64) -> Result<Body, NetError> {
    if held > 0 {
        let answer = net
            .send_streamed(Retry::Once, |client, token| {
                get(client, url, token).header(header::RANGE, format!("bytes={held}-"))
            })
            .await;
        match answer {
            Ok(response) if response.status() != StatusCode::PARTIAL_CONTENT => {
                return Ok(whole(response));
            }
            Ok(response) => {
                if let Some(total) = range_total(&response, held) {
                    return Ok(Body {
                        response,
                        offset: held,
                        total,
                    });
                }
            }
            // Past the end of the file: what is there is none of it to keep.
            Err(error) if error.status() == Some(StatusCode::RANGE_NOT_SATISFIABLE) => {}
            Err(error) => return Err(error),
        }
    }
    let response = net
        .send_streamed(Retry::Once, |client, token| get(client, url, token))
        .await?;
    Ok(whole(response))
}

fn whole(response: Response) -> Body {
    Body {
        total: response.content_length(),
        response,
        offset: 0,
    }
}

/// The size of the whole file, known or not, if `response` starts at `offset`.
fn range_total(response: &Response, offset: u64) -> Option<Option<u64>> {
    let range = response
        .headers()
        .get(header::CONTENT_RANGE)?
        .to_str()
        .ok()?;
    let (span, total) = range.strip_prefix("bytes ")?.split_once('/')?;
    let (start, _end) = span.split_once('-')?;
    (start.parse::<u64>().ok()? == offset).then(|| {
        total
            .parse()
            .ok()
            .or_else(|| Some(offset + response.content_length()?))
    })
}

fn local_error(context: &str, error: &std::io::Error) -> TransferError {
    TransferError::new(local_failure(error), format!("{context}: {error}"))
}

/// For failures of the app's own files, where running out of space is the
/// one cause worth telling apart.
pub(super) fn local_failure(error: &std::io::Error) -> TransferFailure {
    match error.kind() {
        ErrorKind::StorageFull | ErrorKind::QuotaExceeded => TransferFailure::StorageFull,
        _ => TransferFailure::Unknown,
    }
}

/// Downloads the media at `source` to `path` as the server stores it, still
/// encrypted if it is, carrying on from what `path` already holds. What it got
/// stays there when it fails, for the next attempt. `report` hears of the
/// progress and can stop it.
pub(super) async fn fetch(
    net: &Net,
    source: &MediaSource,
    declared_size: Option<u64>,
    path: &Path,
    mut report: impl FnMut(Step) -> Result<(), DownloadError>,
) -> Result<(), DownloadError> {
    let url = media_url(net, uri_of(source), Copy::File).await?;
    let held = tokio::fs::metadata(path)
        .await
        .map_or(0, |metadata| metadata.len());
    report(progress(held, None))?;
    let Body {
        mut response,
        offset,
        total,
    } = open(net, &url, held)
        .await
        .map_err(|error| TransferError::from_net("Download failed", &error))?;
    let expected = total.or(declared_size);
    // Lets `report` refuse a body it knows to be too large before any of it
    // arrives.
    report(progress(offset, expected))?;
    let store_error = |error: std::io::Error| local_error("Could not store the download", &error);
    let mut file =
        tokio::fs::File::from_std(partial_file(path, offset).await.map_err(store_error)?);
    let mut transferred = offset;
    loop {
        let Some(chunk) = next_chunk(&mut response).await? else {
            break;
        };
        file.write_all(&chunk).await.map_err(store_error)?;
        transferred += chunk.len() as u64;
        // A declared size can be wrong; past it, the size is unknown.
        report(progress(
            transferred,
            expected.filter(|total| transferred <= *total),
        ))?;
    }
    file.flush().await.map_err(store_error)?;
    if total.is_some_and(|total| total != transferred) {
        return Err(TransferError::new(
            TransferFailure::Network,
            "Download failed: the connection closed early",
        )
        .into());
    }
    Ok(())
}

/// The file to write at `offset`: what the last attempt got, or a new one.
async fn partial_file(path: &Path, offset: u64) -> std::io::Result<File> {
    let path = path.to_path_buf();
    let opened = tokio::task::spawn_blocking(move || {
        if offset > 0 {
            return File::options().append(true).open(path);
        }
        match std::fs::remove_file(&path) {
            Err(error) if error.kind() != ErrorKind::NotFound => return Err(error),
            _ => {}
        }
        create_private_file(&path)
    });
    opened.await.map_err(std::io::Error::other)?
}

async fn next_chunk(response: &mut Response) -> Result<Option<bytes::Bytes>, TransferError> {
    tokio::time::timeout(IDLE_TIMEOUT, response.chunk())
        .await
        .map_err(|_| TransferError::new(TransferFailure::Timeout, "Download stalled"))?
        .map_err(|error| TransferError::from_net("Download failed", &error.into()))
}

/// Fetches what is small enough to hand over whole, waiting out rate limits
/// as someone is looking at the place it goes.
pub(super) async fn fetch_bytes(
    net: &Net,
    uri: &MxcUri,
    copy: Copy,
) -> Result<Vec<u8>, TransferError> {
    let url = media_url(net, uri, copy).await?;
    let mut response = net
        .send_streamed(Retry::RateLimits, |client, token| get(client, &url, token))
        .await
        .map_err(|error| TransferError::from_net("Download failed", &error))?;
    let mut bytes = Vec::new();
    while let Some(chunk) = next_chunk(&mut response).await? {
        bytes.extend_from_slice(&chunk);
    }
    Ok(bytes)
}

/// A small picture of `uri` for what shows outside the app, where a failure
/// only means going without it.
pub(crate) async fn thumbnail_bytes(net: &Net, uri: &MxcUri, size: u32) -> Option<Vec<u8>> {
    let copy = Copy::Thumbnail {
        width: size,
        height: size,
        animated: false,
    };
    fetch_bytes(net, uri, copy).await.ok()
}

fn decryption_error(error: impl std::fmt::Display) -> TransferError {
    TransferError::new(
        TransferFailure::Decryption,
        format!("Could not decrypt the download: {error}"),
    )
}

/// Decrypts what [`fetch_bytes`] got, and checks its hash.
pub(super) fn decrypt_bytes(
    bytes: &[u8],
    info: MediaEncryptionInfo,
) -> Result<Vec<u8>, TransferError> {
    let mut reader = bytes;
    let mut decryptor = AttachmentDecryptor::new(&mut reader, info).map_err(decryption_error)?;
    let mut plain = Vec::with_capacity(bytes.len());
    decryptor
        .read_to_end(&mut plain)
        .map_err(decryption_error)?;
    Ok(plain)
}

/// Decrypts the downloaded `input` into `output`, reporting like [`fetch`].
/// Whatever fails the hash leaves nothing to keep of `output`, which the
/// caller removes.
pub(super) fn decrypt(
    input: &Path,
    output: &Path,
    info: MediaEncryptionInfo,
    mut report: impl FnMut(Step) -> Result<(), DownloadError>,
) -> Result<(), DownloadError> {
    let store_error = |error: std::io::Error| local_error("Could not decrypt the download", &error);
    let input_file = File::open(input).map_err(store_error)?;
    let total = input_file.metadata().map_err(store_error)?.len();
    let mut reader = BufReader::new(input_file);
    let mut decryptor = AttachmentDecryptor::new(&mut reader, info).map_err(decryption_error)?;
    let _ = std::fs::remove_file(output);
    let mut writer = create_private_file(output).map_err(store_error)?;
    let progress = |transferred| Step::Progress {
        phase: TransferPhase::Decrypting,
        transferred,
        total: Some(total),
    };
    report(progress(0))?;
    let mut buffer = vec![0u8; COPY_CHUNK_SIZE];
    let mut transferred = 0u64;
    loop {
        // Reading only fails on a hash mismatch at the end: the input is a
        // local file that was just written.
        let read = decryptor.read(&mut buffer).map_err(decryption_error)?;
        if read == 0 {
            break;
        }
        writer.write_all(&buffer[..read]).map_err(store_error)?;
        transferred += read as u64;
        report(progress(transferred))?;
    }
    writer.sync_all().map_err(store_error)?;
    Ok(())
}

fn progress(transferred: u64, total: Option<u64>) -> Step {
    Step::Progress {
        phase: TransferPhase::Downloading,
        transferred,
        total,
    }
}
