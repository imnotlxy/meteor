//! A media repository for tests, which unlike the scripted server speaks in
//! bytes: it serves ranges, breaks connections where a test says, and takes
//! uploads a chunk at a time, so a file of any size passes through it without
//! adding to what a test measures.

use super::{Emitter, Media};
use crate::{
    accounts::{AccountEvent, AccountTasks, events::MediaFileProgress},
    crypto::test_server::net_at,
    testing::{ScratchDir, scratch_dir},
};
use meteor_dto::{TransferData, TransferPhase};

use meteor_store::Store;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    collections::{HashMap, VecDeque},
    path::{Path, PathBuf},
    sync::{Arc, Mutex, MutexGuard, PoisonError},
};
use tokio::{
    fs::File,
    io::{AsyncReadExt, AsyncSeekExt, AsyncWriteExt},
    net::{TcpListener, TcpStream},
    sync::{Notify, watch},
};

const USER: &str = "@alice:localhost";
const SERVE_CHUNK: usize = 64 * 1024;

/// What the server holds under a media id.
#[derive(Clone)]
pub(crate) enum Content {
    Bytes(Arc<Vec<u8>>),
    File(PathBuf),
}

impl Content {
    pub(crate) fn bytes(bytes: impl Into<Vec<u8>>) -> Self {
        Self::Bytes(Arc::new(bytes.into()))
    }

    async fn size(&self) -> u64 {
        match self {
            Self::Bytes(bytes) => bytes.len() as u64,
            Self::File(path) => match tokio::fs::metadata(path).await {
                Ok(metadata) => metadata.len(),
                Err(error) => panic!("{path:?}: {error}"),
            },
        }
    }

    async fn write_to(&self, stream: &mut TcpStream, start: u64, end: u64) -> Option<u64> {
        let mut sent = 0;
        match self {
            Self::Bytes(bytes) => {
                for part in bytes[start as usize..end as usize].chunks(SERVE_CHUNK) {
                    stream.write_all(part).await.ok()?;
                    sent += part.len() as u64;
                }
            }
            Self::File(path) => {
                let mut file = File::open(path).await.ok()?;
                file.seek(std::io::SeekFrom::Start(start)).await.ok()?;
                let mut buffer = vec![0u8; SERVE_CHUNK];
                while start + sent < end {
                    let wanted = SERVE_CHUNK.min((end - start - sent) as usize);
                    let read = file.read(&mut buffer[..wanted]).await.ok()?;
                    if read == 0 {
                        break;
                    }
                    stream.write_all(&buffer[..read]).await.ok()?;
                    sent += read as u64;
                }
            }
        }
        Some(sent)
    }
}

/// How the next body of a media id breaks off.
#[derive(Clone)]
pub(crate) enum BodyEnd {
    /// The connection closes after so many bytes.
    CutAt(u64),
    /// Nothing follows these bytes until the client hangs up.
    HoldAt(u64, Arc<HeldBody>),
    /// The rest follows these bytes once the test releases it.
    Pause(u64, Arc<HeldBody>),
}

/// Tells a test where a held body stands.
#[derive(Default)]
pub(crate) struct HeldBody {
    reached: Notify,
    hung_up: Notify,
    released: Notify,
}

impl HeldBody {
    pub(crate) async fn until_reached(&self) {
        self.reached.notified().await;
    }

    pub(crate) async fn until_hung_up(&self) {
        self.hung_up.notified().await;
    }

    pub(crate) fn release(&self) {
        self.released.notify_one();
    }
}

/// An upload the server took in whole.
#[derive(Clone, Debug)]
pub(crate) struct Received {
    pub(crate) content_type: String,
    pub(crate) sha256: Vec<u8>,
}

#[derive(Default)]
struct State {
    v1_media: bool,
    served: HashMap<String, Content>,
    body_ends: HashMap<String, VecDeque<BodyEnd>>,
    ignores_ranges: bool,
    sends_no_length: bool,
    rejects_ranges: bool,
    failures: VecDeque<(String, &'static str, Value)>,
    max_upload_size: Option<u64>,
    lines: Vec<String>,
    ranges: Vec<Option<String>>,
    bytes_served: u64,
    uploads: Vec<Received>,
    keep_uploads: Option<PathBuf>,
    next_upload: u64,
    upload_holds: VecDeque<(u64, Arc<HeldBody>)>,
    room_encrypted: bool,
    encrypts_room_after_upload: bool,
}

/// The running server.
#[derive(Clone)]
pub(crate) struct MediaServer {
    pub(crate) url: String,
    state: Arc<Mutex<State>>,
}

impl MediaServer {
    pub(crate) async fn start() -> Self {
        let listener = match TcpListener::bind("127.0.0.1:0").await {
            Ok(listener) => listener,
            Err(error) => panic!("binding failed: {error}"),
        };
        let url = match listener.local_addr() {
            Ok(address) => format!("http://{address}"),
            Err(error) => panic!("reading the address failed: {error}"),
        };
        let state = Arc::new(Mutex::new(State {
            v1_media: true,
            ..State::default()
        }));
        let server = Self { url, state };
        let serving = server.clone();
        tokio::spawn(async move {
            while let Ok((stream, _)) = listener.accept().await {
                let serving = serving.clone();
                tokio::spawn(async move { serving.answer(stream).await });
            }
        });
        server
    }

    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub(crate) fn serve(&self, media_id: &str, content: Content) {
        self.state().served.insert(media_id.to_owned(), content);
    }

    pub(crate) fn speak_only_legacy_media(&self) {
        self.state().v1_media = false;
    }

    pub(crate) fn ignore_ranges(&self) {
        self.state().ignores_ranges = true;
    }

    pub(crate) fn reject_ranges(&self) {
        self.state().rejects_ranges = true;
    }

    pub(crate) fn send_no_length(&self) {
        self.state().sends_no_length = true;
    }

    pub(crate) fn set_max_upload_size(&self, size: u64) {
        self.state().max_upload_size = Some(size);
    }

    pub(crate) fn set_room_encrypted(&self) {
        self.state().room_encrypted = true;
    }

    /// Turns the room encrypted as soon as the next upload is in.
    pub(crate) fn encrypt_room_after_upload(&self) {
        self.state().encrypts_room_after_upload = true;
    }

    /// Keeps what is uploaded from now on, in files and to be served.
    pub(crate) fn keep_uploads_in(&self, folder: &Path) {
        self.state().keep_uploads = Some(folder.to_owned());
    }

    pub(crate) fn end_next_body(&self, media_id: &str, end: BodyEnd) {
        let mut state = self.state();
        let ends = state.body_ends.entry(media_id.to_owned());
        ends.or_default().push_back(end);
    }

    /// Stops reading the next upload after `bytes` of its body, until the
    /// client hangs up.
    pub(crate) fn hold_next_upload_at(&self, bytes: u64) -> Arc<HeldBody> {
        let held = Arc::new(HeldBody::default());
        self.state().upload_holds.push_back((bytes, held.clone()));
        held
    }

    /// Answers the next request whose line has `fragment` with `status`.
    pub(crate) fn fail_next(&self, fragment: &str, status: &'static str, body: Value) {
        let failure = (fragment.to_owned(), status, body);
        self.state().failures.push_back(failure);
    }

    pub(crate) fn lines(&self) -> Vec<String> {
        self.state().lines.clone()
    }

    pub(crate) fn count(&self, fragment: &str) -> usize {
        let state = self.state();
        state
            .lines
            .iter()
            .filter(|line| line.contains(fragment))
            .count()
    }

    /// The `Range` header of each media request, in order.
    pub(crate) fn ranges(&self) -> Vec<Option<String>> {
        self.state().ranges.clone()
    }

    pub(crate) fn bytes_served(&self) -> u64 {
        self.state().bytes_served
    }

    pub(crate) fn uploads(&self) -> Vec<Received> {
        self.state().uploads.clone()
    }

    async fn answer(&self, mut stream: TcpStream) {
        let mut head = Vec::new();
        let mut buffer = [0u8; 4096];
        let split = loop {
            if let Some(at) = head.windows(4).position(|window| window == b"\r\n\r\n") {
                break at + 4;
            }
            match stream.read(&mut buffer).await {
                Ok(0) | Err(_) => return,
                Ok(read) => head.extend_from_slice(&buffer[..read]),
            }
        };
        let body_start = head.split_off(split);
        let head = String::from_utf8_lossy(&head).into_owned();
        let mut lines = head.split("\r\n");
        let line = lines.next().unwrap_or_default().to_owned();
        let headers: HashMap<String, String> = lines
            .filter_map(|header| header.split_once(": "))
            .map(|(name, value)| (name.to_ascii_lowercase(), value.to_owned()))
            .collect();
        self.state().lines.push(line.clone());

        let failure = {
            let mut state = self.state();
            let index = state
                .failures
                .iter()
                .position(|(text, ..)| line.contains(text));
            index.and_then(|index| state.failures.remove(index))
        };
        if let Some((_, status, body)) = failure {
            discard_body(&mut stream, &headers, body_start.len()).await;
            respond_json(&mut stream, status, &body).await;
            return;
        }
        if line.contains("/versions") {
            let versions = match self.state().v1_media {
                true => json!(["v1.11"]),
                false => json!(["v1.1"]),
            };
            respond_json(&mut stream, "200 OK", &json!({ "versions": versions })).await;
        } else if line.contains("/media/") && line.contains("/config") {
            self.answer_config(&mut stream, &line).await;
        } else if line.starts_with("POST") && line.contains("/upload") {
            self.take_upload(&mut stream, &headers, body_start).await;
        } else if line.contains("/m.room.encryption") {
            self.answer_encryption(&mut stream).await;
        } else if line.contains("/download/") || line.contains("/thumbnail/") {
            self.serve_media(&mut stream, &line, &headers).await;
        } else {
            respond_json(&mut stream, "404 Not Found", &not_found()).await;
        }
    }

    async fn answer_config(&self, stream: &mut TcpStream, line: &str) {
        let v1 = self.state().v1_media;
        let limit = self.state().max_upload_size;
        match limit {
            Some(limit) if v1 == line.contains("/client/v1/") => {
                let body = json!({ "m.upload.size": limit });
                respond_json(stream, "200 OK", &body).await;
            }
            _ => respond_json(stream, "404 Not Found", &not_found()).await,
        }
    }

    async fn answer_encryption(&self, stream: &mut TcpStream) {
        if self.state().room_encrypted {
            let body = json!({ "algorithm": "m.megolm.v1.aes-sha2" });
            respond_json(stream, "200 OK", &body).await;
        } else {
            respond_json(stream, "404 Not Found", &not_found()).await;
        }
    }

    async fn take_upload(
        &self,
        stream: &mut TcpStream,
        headers: &HashMap<String, String>,
        start: Vec<u8>,
    ) {
        let declared: u64 = length_of(headers);
        let (media_id, kept_at, hold) = {
            let mut state = self.state();
            state.next_upload += 1;
            let media_id = format!("uploaded{}", state.next_upload);
            let kept_at = state
                .keep_uploads
                .as_ref()
                .map(|folder| folder.join(&media_id));
            (media_id, kept_at, state.upload_holds.pop_front())
        };
        let mut kept = match &kept_at {
            Some(path) => File::create(path).await.ok(),
            None => None,
        };
        let mut digest = Sha256::new();
        let mut size = 0u64;
        let mut chunk = start;
        let mut buffer = vec![0u8; SERVE_CHUNK];
        loop {
            digest.update(&chunk);
            size += chunk.len() as u64;
            if let Some(kept) = &mut kept {
                let _ = kept.write_all(&chunk).await;
            }
            if let Some((bytes, held)) = &hold
                && size >= *bytes
            {
                held.reached.notify_one();
                while matches!(stream.read(&mut buffer).await, Ok(read) if read > 0) {}
                held.hung_up.notify_one();
                return;
            }
            if size >= declared {
                break;
            }
            match stream.read(&mut buffer).await {
                Ok(0) | Err(_) => return,
                Ok(read) => chunk = buffer[..read].to_vec(),
            }
        }
        if let Some(mut kept) = kept {
            let _ = kept.flush().await;
        }
        let received = Received {
            content_type: headers.get("content-type").cloned().unwrap_or_default(),
            sha256: digest.finalize().to_vec(),
        };
        {
            let mut state = self.state();
            state.uploads.push(received);
            state.room_encrypted |= state.encrypts_room_after_upload;
            if let Some(path) = kept_at {
                state.served.insert(media_id.clone(), Content::File(path));
            }
        }
        let body = json!({ "content_uri": format!("mxc://localhost/{media_id}") });
        respond_json(stream, "200 OK", &body).await;
    }

    async fn serve_media(
        &self,
        stream: &mut TcpStream,
        line: &str,
        headers: &HashMap<String, String>,
    ) {
        let path = line.split(' ').nth(1).unwrap_or_default();
        let media_id = path.split('?').next().unwrap_or_default();
        let media_id = media_id.rsplit('/').next().unwrap_or_default().to_owned();
        let range = headers.get("range").cloned();
        let (content, end, ignores_ranges, rejects_ranges, no_length) = {
            let mut state = self.state();
            state.ranges.push(range.clone());
            let end = state
                .body_ends
                .get_mut(&media_id)
                .and_then(VecDeque::pop_front);
            (
                state.served.get(&media_id).cloned(),
                end,
                state.ignores_ranges,
                state.rejects_ranges,
                state.sends_no_length,
            )
        };
        let Some(content) = content else {
            respond_json(stream, "404 Not Found", &not_found()).await;
            return;
        };
        let size = content.size().await;
        let start = range
            .filter(|_| !ignores_ranges)
            .as_deref()
            .and_then(|range| range.strip_prefix("bytes="))
            .and_then(|range| range.strip_suffix('-'))
            .and_then(|start| start.parse::<u64>().ok());
        if start.is_some() && rejects_ranges {
            let header = "HTTP/1.1 416 Range Not Satisfiable\r\ncontent-length: 0\r\nconnection: close\r\n\r\n";
            let _ = stream.write_all(header.as_bytes()).await;
            return;
        }
        let offset = start.unwrap_or(0);
        let length = match no_length {
            true => String::new(),
            false => format!("content-length: {}\r\n", size - offset),
        };
        let status = match start {
            Some(start) => format!(
                "206 Partial Content\r\ncontent-range: bytes {start}-{}/{size}",
                size.saturating_sub(1)
            ),
            None => "200 OK".to_owned(),
        };
        let head = format!(
            "HTTP/1.1 {status}\r\ncontent-type: application/octet-stream\r\n{length}connection: close\r\n\r\n"
        );
        if stream.write_all(head.as_bytes()).await.is_err() {
            return;
        }
        let stop = match &end {
            Some(BodyEnd::CutAt(bytes) | BodyEnd::HoldAt(bytes, _) | BodyEnd::Pause(bytes, _)) => {
                (offset + bytes).min(size)
            }
            None => size,
        };
        let sent = content.write_to(stream, offset, stop).await.unwrap_or(0);
        self.state().bytes_served += sent;
        if let Some(BodyEnd::Pause(_, held)) = &end {
            held.reached.notify_one();
            held.released.notified().await;
            let rest = content.write_to(stream, stop, size).await.unwrap_or(0);
            self.state().bytes_served += rest;
        }
        if let Some(BodyEnd::HoldAt(_, held)) = end {
            held.reached.notify_one();
            let mut buffer = [0u8; 64];
            while matches!(stream.read(&mut buffer).await, Ok(read) if read > 0) {}
            held.hung_up.notify_one();
        }
    }
}

fn not_found() -> Value {
    json!({ "errcode": "M_NOT_FOUND", "error": "not here" })
}

fn length_of(headers: &HashMap<String, String>) -> u64 {
    let length = headers.get("content-length");
    length.and_then(|length| length.parse().ok()).unwrap_or(0)
}

async fn discard_body(stream: &mut TcpStream, headers: &HashMap<String, String>, read: usize) {
    let mut left = length_of(headers).saturating_sub(read as u64);
    let mut buffer = vec![0u8; SERVE_CHUNK];
    while left > 0 {
        match stream.read(&mut buffer).await {
            Ok(0) | Err(_) => return,
            Ok(read) => left = left.saturating_sub(read as u64),
        }
    }
}

async fn respond_json(stream: &mut TcpStream, status: &str, body: &Value) {
    let body = body.to_string();
    let response = format!(
        "HTTP/1.1 {status}\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{body}",
        body.len()
    );
    let _ = stream.write_all(response.as_bytes()).await;
}

/// [`Media`] of a signed-in account against a [`MediaServer`], with everything
/// it reports.
pub(crate) struct Rig {
    pub(crate) server: MediaServer,
    pub(crate) media: Media,
    pub(crate) tasks: AccountTasks,
    pub(crate) dir: ScratchDir,
    pub(crate) progress: Arc<Mutex<Vec<MediaFileProgress>>>,
    changes: watch::Receiver<u64>,
}

impl Rig {
    pub(crate) async fn start(name: &str) -> Self {
        Self::on(name, MediaServer::start().await).await
    }

    pub(crate) async fn on(name: &str, server: MediaServer) -> Self {
        let dir = scratch_dir(name);
        let net = net_at(&dir, &server.url, USER, "DEVICE");
        let store = match Store::open(&dir.join("state.sqlite3")).await {
            Ok(store) => Arc::new(store),
            Err(error) => panic!("{error}"),
        };
        let (changed, changes) = watch::channel(0u64);
        let progress = Arc::new(Mutex::new(Vec::new()));
        let heard = progress.clone();
        let emitter = Emitter::new(
            move |event: AccountEvent| {
                drop(event);
                changed.send_modify(|count| *count += 1);
            },
            move |event: MediaFileProgress| {
                let mut heard = heard.lock().unwrap_or_else(PoisonError::into_inner);
                heard.push(event);
            },
        );
        let tasks = AccountTasks::new();
        let root = dir.join("media");
        let media = Media::with_emitter(net, store.clone(), &root, tasks.clone(), emitter);
        Self {
            server,
            media,
            tasks,
            dir,
            progress,
            changes,
        }
    }

    pub(crate) fn path(&self, name: &str) -> PathBuf {
        self.dir.join(name)
    }

    pub(crate) fn net(&self) -> &meteor_net::Net {
        &self.media.inner.net
    }

    /// Waits until the transfer `id` matches `condition`, which is looked at
    /// again whenever a transfer changes.
    pub(crate) async fn until(
        &self,
        id: &str,
        condition: impl Fn(&TransferData) -> bool,
    ) -> TransferData {
        let mut changes = self.changes.clone();
        loop {
            changes.borrow_and_update();
            if let Some(data) = self.media.inner.transfers.snapshot(id)
                && condition(&data)
            {
                return data;
            }
            if changes.changed().await.is_err() {
                panic!("the transfers are gone");
            }
        }
    }

    pub(crate) async fn until_phase(&self, id: &str, phase: TransferPhase) -> TransferData {
        self.until(id, |data| data.phase == phase).await
    }
}

/// A JPEG as a phone's camera writes it, 3000 by 4000 pixels in about six
/// megabytes, which grain like a sensor's gives it.
pub(crate) fn camera_photo() -> Vec<u8> {
    use image::{ImageEncoder, Rgb, RgbImage, codecs::jpeg::JpegEncoder};
    let (width, height) = (3000, 4000);
    let mut grain = 0x2545_f491_u32;
    let picture = RgbImage::from_fn(width, height, |x, y| {
        grain ^= grain << 13;
        grain ^= grain >> 17;
        grain ^= grain << 5;
        let noise = (grain % CAMERA_GRAIN) as u8;
        let red = (x * 190 / width) as u8 + noise;
        let green = (y * 190 / height) as u8 + noise;
        Rgb([red, green, 90 + noise])
    });
    let mut bytes = Vec::new();
    let written = JpegEncoder::new_with_quality(&mut bytes, 90).write_image(
        picture.as_raw(),
        width,
        height,
        image::ExtendedColorType::Rgb8,
    );
    assert!(written.is_ok(), "{written:?}");
    bytes
}

const CAMERA_GRAIN: u32 = 64;

/// Bytes that aren't all alike, without holding them.
pub(crate) fn write_pattern_file(path: &Path, size: usize) {
    use std::io::Write;
    let mut file = match std::fs::File::create(path) {
        Ok(file) => std::io::BufWriter::new(file),
        Err(error) => panic!("{path:?}: {error}"),
    };
    let block: Vec<u8> = (0..SERVE_CHUNK)
        .map(|index| (index * 31 % 251) as u8)
        .collect();
    let mut left = size;
    while left > 0 {
        let part = left.min(block.len());
        if let Err(error) = file.write_all(&block[..part]) {
            panic!("{error}");
        }
        left -= part;
    }
    if let Err(error) = file.flush() {
        panic!("{error}");
    }
}

/// The hash of a file, read a block at a time.
pub(crate) fn file_sha256(path: &Path) -> Vec<u8> {
    use std::io::Read;
    let mut file = match std::fs::File::open(path) {
        Ok(file) => file,
        Err(error) => panic!("{path:?}: {error}"),
    };
    let mut digest = Sha256::new();
    let mut buffer = vec![0u8; SERVE_CHUNK];
    loop {
        match file.read(&mut buffer) {
            Ok(0) => return digest.finalize().to_vec(),
            Ok(read) => digest.update(&buffer[..read]),
            Err(error) => panic!("{error}"),
        }
    }
}
