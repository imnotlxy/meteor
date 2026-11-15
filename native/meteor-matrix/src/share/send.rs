//! Takes what was shared to the room: text as a message, each file uploaded
//! and sent as one, in the order they were given.

use super::{Session, scratch::Scratch};
use crate::accounts::events::AccountEvent;
use crate::crypto::{CryptoError, OutgoingHost, OutgoingRequests, pause};
use crate::media::{
    Destination, FileAttachment, KeepMetadata, Media, PictureAttachment, Recipe, VideoAttachment,
    VideoThumbnailFile,
};
use crate::rooms::stored_encryption;
use crate::send::{MachineMessages, MediaUploader, RoomGates, UploadError, merge_fields};
use crate::{media::Emitter, runtime::STATE_DATABASE};
use futures_util::future::BoxFuture;
use matrix_sdk_crypto::types::requests::RoomMessageRequest;
use meteor_dto::{ErrorCode, HubError, HubResult, ShareProgressData};
use meteor_net::NetError;
use meteor_store::{ReadStore, RoomEncryption, RoomRow as StoredRoom, StoreError};
use ruma::{
    OwnedRoomId, OwnedTransactionId, RoomId, UserId,
    api::client::message::send_message_event,
    events::{AnyMessageLikeEventContent, MessageLikeEventType},
    serde::Raw,
};
use serde_json::{Value, json};
use std::{
    path::PathBuf,
    sync::{
        Arc,
        atomic::{AtomicU32, Ordering},
    },
};

const CONTEXT: &str = "Sharing failed";
/// What a chat shows in place. Anything else goes as a file.
const IMAGE_TYPES: [&str; 4] = ["image/jpeg", "image/png", "image/gif", "image/webp"];

/// One shared file, with what the platform read of it. Nothing here decodes
/// a picture: the process is allowed too little memory for that next to all
/// else it holds. So a picture comes scaled down already, with its size and
/// a small copy of it, and one that comes without them goes as a file.
pub struct SharedFile {
    pub path: PathBuf,
    pub file_name: String,
    pub mime_type: String,
    /// Of an image or a video.
    pub width: u32,
    pub height: u32,
    pub duration_millis: Option<u64>,
    pub is_animated: bool,
    /// The small copy of a picture, or a still of a video.
    pub thumbnail: Option<VideoThumbnailFile>,
}

pub struct ShareRequest {
    /// Names the share across attempts: what one attempt got through, the
    /// next one doesn't send again.
    pub share_id: String,
    pub account_id: String,
    pub room_id: OwnedRoomId,
    pub text: Option<String>,
    pub files: Vec<SharedFile>,
}

pub type Progress = Arc<dyn Fn(ShareProgressData) + Send + Sync>;

enum Message<'a> {
    Text(&'a str),
    File(&'a SharedFile, Option<&'a str>),
}

/// The text is the caption of a file that comes alone. With more files it
/// belongs to none of them, and goes first.
fn messages_of(request: &ShareRequest) -> Vec<Message<'_>> {
    let text = request
        .text
        .as_deref()
        .filter(|text| !text.trim().is_empty());
    match (request.files.as_slice(), text) {
        ([file], caption) => vec![Message::File(file, caption)],
        (files, text) => text
            .map(Message::Text)
            .into_iter()
            .chain(files.iter().map(|file| Message::File(file, None)))
            .collect(),
    }
}

pub(super) fn net_failure(error: &NetError) -> HubError {
    if error.is_signed_out() {
        return HubError::new(ErrorCode::NeedsSignIn, CONTEXT);
    }
    error.to_hub(CONTEXT)
}

fn crypto_failure(error: &CryptoError) -> HubError {
    match error {
        CryptoError::Net(error) => net_failure(error),
        other => HubError::new(ErrorCode::Unknown, format!("{CONTEXT}: {other}")),
    }
}

fn upload_failure(error: &UploadError) -> HubError {
    match error {
        UploadError::Net(error) => net_failure(error),
        UploadError::Failed(failure) => failure.to_hub(CONTEXT),
    }
}

fn store_failure(error: impl std::fmt::Display) -> HubError {
    HubError::new(ErrorCode::Unknown, format!("{CONTEXT}: {error}"))
}

/// The machine's own messages are those of verifications, which nothing
/// starts here.
struct NoVerifications;

impl OutgoingHost for NoVerifications {
    fn send_room_message<'a>(
        &'a self,
        _request: &'a RoomMessageRequest,
        _verifying: Option<&'a UserId>,
    ) -> BoxFuture<'a, Result<send_message_event::v3::Response, CryptoError>> {
        Box::pin(async { Err(CryptoError::NoRoomMessages) })
    }
}

/// What came of handing a message to the room.
enum Handed {
    Sent,
    /// The room encrypts by now, and the media of the message went to the
    /// server before it did, for the server to read. Nothing was sent.
    MediaInTheClear,
}

/// Whether what an upload gave points at anything the server can read.
fn is_in_the_clear(fields: &Value) -> bool {
    fields["url"].is_string() || fields["info"]["thumbnail_url"].is_string()
}

struct Reporter {
    share_id: String,
    messages: u32,
    sent: AtomicU32,
    progress: Progress,
}

impl Reporter {
    fn report(&self, transferred_bytes: u64, total_bytes: Option<u64>) {
        (self.progress)(ShareProgressData {
            share_id: self.share_id.clone(),
            sent: self.sent.load(Ordering::SeqCst),
            messages: self.messages,
            transferred_bytes,
            total_bytes,
        });
    }

    fn one_more_sent(&self) {
        self.sent.fetch_add(1, Ordering::SeqCst);
        self.report(0, None);
    }
}

impl Session {
    /// Brings what is stored of the room along, by the app or else by the
    /// share that listed it: a room known to be encrypted stays that for the
    /// upload and the message, whatever the server says of it now. One not
    /// known to be is asked about before each message, see
    /// [`MachineMessages::encrypts`].
    async fn bring_room(&self, scratch: &Scratch, room_id: &RoomId) -> HubResult<()> {
        let native = self.dir.native();
        let of_app = match ReadStore::open(native.join(STATE_DATABASE)).await {
            Ok(reader) => Some(reader),
            Err(StoreError::Missing | StoreError::OlderSchema { .. }) => None,
            Err(error) => return Err(store_failure(error)),
        };
        let of_share = super::list::reader(&native).await.map_err(store_failure)?;
        let mut room: Option<StoredRoom> = None;
        for reader in of_app.into_iter().chain(of_share) {
            let wanted = room_id.to_owned();
            let read = reader.read(move |tx| {
                let Some(mut room) = tx.room(&wanted)? else {
                    return Ok(None);
                };
                room.encryption = stored_encryption(tx, &room)?;
                Ok(Some(room))
            });
            let found = read.await.map_err(store_failure)?;
            room = match (room, found) {
                (Some(known), Some(found)) if found.encryption == RoomEncryption::Encrypted => {
                    Some(StoredRoom {
                        encryption: RoomEncryption::Encrypted,
                        ..known
                    })
                }
                (known, found) => known.or(found),
            };
        }
        let room = room.ok_or_else(|| HubError::not_found("The room to share to is not known"))?;
        scratch
            .store
            .write_durable(move |tx| tx.put_room(&room))
            .await
            .map_err(store_failure)
    }

    async fn send_message(
        &self,
        messages: &MachineMessages,
        room_id: &RoomId,
        transaction: &OwnedTransactionId,
        content: &Value,
        media_in_the_clear: bool,
    ) -> Result<Handed, CryptoError> {
        let content: Raw<AnyMessageLikeEventContent> = Raw::new(content)?.cast_unchecked();
        let request = |event_type: MessageLikeEventType,
                       content: Raw<AnyMessageLikeEventContent>| {
            send_message_event::v3::Request::new_raw(
                room_id.to_owned(),
                transaction.clone(),
                event_type,
                content,
            )
        };
        if !messages.encrypts(room_id).await? {
            let message = request(MessageLikeEventType::RoomMessage, content);
            messages.send_plain(message).await?;
            return Ok(Handed::Sent);
        }
        // A room never stops encrypting, so from here on the message goes
        // out encrypted or not at all.
        if media_in_the_clear {
            return Ok(Handed::MediaInTheClear);
        }
        let driver = self.driver().await?;
        let outgoing =
            OutgoingRequests::new(driver.clone(), self.net.clone(), Arc::new(NoVerifications));
        loop {
            let sent = messages
                .send_through(
                    &outgoing,
                    room_id,
                    "m.room.message",
                    content.clone(),
                    request,
                )
                .await;
            match sent {
                // The app or a notification took the store meanwhile. Nothing
                // holds a guard across this wait.
                Err(CryptoError::Outrun) => driver.outrun_settled().await,
                Ok(_) => return Ok(Handed::Sent),
                Err(error) => return Err(error),
            }
        }
    }

    /// Uploads what `recipe` staged and sends its message. The staged file
    /// stays until the message is out: a room that turns encrypted after the
    /// upload gets it uploaded again, encrypted this time, as often as that
    /// takes, which is once.
    async fn send_file(
        &self,
        media: &Media,
        messages: &MachineMessages,
        recipe: &Recipe,
    ) -> HubResult<()> {
        let room_id = &**recipe.room_id();
        loop {
            let fields = media
                .upload(room_id, &recipe.row_content())
                .await
                .map_err(|error| upload_failure(&error))?;
            pause::at("share.uploaded").await;
            let mut content = recipe.message().clone();
            merge_fields(&mut content, &fields);
            let handed = self
                .send_message(
                    messages,
                    room_id,
                    recipe.message_transaction(),
                    &content,
                    is_in_the_clear(&fields),
                )
                .await
                .map_err(|error| crypto_failure(&error))?;
            if matches!(handed, Handed::Sent) {
                return Ok(());
            }
        }
    }

    pub(super) async fn deliver(
        &self,
        scratch: &Scratch,
        request: &ShareRequest,
        progress: Progress,
    ) -> HubResult<()> {
        let room_id = &*request.room_id;
        self.bring_room(scratch, room_id).await?;
        let messages = messages_of(request);
        let reporter = Arc::new(Reporter {
            share_id: request.share_id.clone(),
            messages: u32::try_from(messages.len()).unwrap_or(u32::MAX),
            sent: AtomicU32::new(0),
            progress,
        });
        let for_transfers = reporter.clone();
        let emitter = Emitter::new(
            move |event| {
                if let AccountEvent::TransferUpdated(transfer) = event {
                    for_transfers.report(transfer.transferred_bytes, transfer.total_bytes);
                }
            },
            |_| {},
        );
        let media = Media::with_emitter(
            self.net.clone(),
            scratch.store.clone(),
            &scratch.media_root(),
            scratch.tasks.clone(),
            emitter,
        );
        let sender = MachineMessages::new(
            self.net.clone(),
            scratch.store.clone(),
            Arc::new(RoomGates::default()),
        )
        .asking_for_devices();
        reporter.report(0, None);
        for (index, message) in messages.iter().enumerate() {
            let transaction =
                OwnedTransactionId::from(format!("share-{}-{index}", request.share_id));
            if self.has_delivered(&transaction) {
                reporter.one_more_sent();
                continue;
            }
            match message {
                Message::Text(text) => {
                    let content = json!({ "msgtype": "m.text", "body": text });
                    self.send_message(&sender, room_id, &transaction, &content, false)
                        .await
                        .map_err(|error| crypto_failure(&error))?;
                }
                Message::File(file, caption) => {
                    let destination = Destination {
                        room_id: request.room_id.clone(),
                        message_transaction: transaction.clone(),
                    };
                    let recipe = stage(&media, destination, file, *caption).await?;
                    let sent = self.send_file(&media, &sender, &recipe).await;
                    media.forget_recipe(&recipe).await;
                    sent?;
                }
            }
            self.set_delivered(transaction);
            reporter.one_more_sent();
        }
        Ok(())
    }
}

async fn stage(
    media: &Media,
    destination: Destination,
    file: &SharedFile,
    caption: Option<&str>,
) -> HubResult<Recipe> {
    let size = tokio::fs::metadata(&file.path)
        .await
        .map_err(|error| store_failure(format!("{}: {error}", file.file_name)))?
        .len();
    let attachment = FileAttachment {
        file_name: file.file_name.clone(),
        mime_type: file.mime_type.clone(),
        path: file.path.clone(),
        size,
        caption: caption.map(str::to_owned),
        // The file is the extension's own copy, which stays until the share
        // is over.
        is_temporary: false,
    };
    let is_measured = file.width > 0 && file.height > 0;
    if file.mime_type.starts_with("video/") {
        let video = VideoAttachment {
            file: attachment,
            width: file.width,
            height: file.height,
            duration_millis: file.duration_millis,
            thumbnail: file.thumbnail.clone(),
            // A share has nobody to ask, and goes like a picture nothing here
            // can process: as it is.
            keep_metadata: KeepMetadata::WhenNotRemovable,
        };
        return media.stage_video(destination, video, json!({})).await;
    }
    if !file.mime_type.starts_with("image/") {
        return media.stage_file(destination, attachment, json!({})).await;
    }
    match &file.thumbnail {
        Some(thumbnail) if is_measured && IMAGE_TYPES.contains(&file.mime_type.as_str()) => {
            let picture = PictureAttachment {
                file: attachment,
                width: file.width,
                height: file.height,
                is_animated: file.is_animated,
                thumbnail: thumbnail.clone(),
            };
            media.stage_picture(destination, picture, json!({})).await
        }
        _ => {
            media
                .stage_document(destination, attachment, json!({}))
                .await
        }
    }
}
