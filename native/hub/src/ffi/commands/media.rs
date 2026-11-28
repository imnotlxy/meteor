//! The commands of the media domain.

use super::{
    Call, Routed,
    support::{BytesResultExt, UnitResultExt, parse, unit},
};
use crate::ffi::runtime::{CommandOutput, issuing_port_generation};
use meteor_dto::{ErrorCode, HubError};
use meteor_matrix::{
    accounts::Account,
    media::{FileRequest, MessageImageFormat, SaveRequest, media_source},
    runtime::Session,
    send::RoomMessages,
};
use serde::Deserialize;
use std::{path::PathBuf, sync::Arc};

pub(super) fn dispatch(call: Call<'_>) -> Routed<'_> {
    match call.name {
        "message_image" => Ok(Box::pin(async move {
            let args: MessageImageArgs = parse(call.args)?;
            let session = session_of(call.account()?)?;
            session.known_room(&args.room_id).await?;
            let source = media_source(&args.image_source, "image source")?;
            let thumbnail_source = args
                .image_thumbnail_source
                .as_deref()
                .map(|source| media_source(source, "image thumbnail source"))
                .transpose()?;
            let format = MessageImageFormat {
                width: args.width,
                height: args.height,
                original: args.original,
                animated: args.animated,
            };
            session
                .media
                .message_image(source, thumbnail_source, format, args.refetch)
                .await
                .optional_bytes()
        })),
        "mxc_image" => Ok(Box::pin(async move {
            let args: MxcImageArgs = parse(call.args)?;
            let session = session_of(call.account()?)?;
            session
                .media
                .mxc_image(
                    &args.url,
                    args.width,
                    args.height,
                    args.original,
                    args.refetch,
                )
                .await
                .optional_bytes()
        })),
        "link_preview" => Ok(Box::pin(async move {
            let args: LinkPreviewArgs = parse(call.args)?;
            let answer = meteor_matrix::ops::link_preview(
                call.account()?,
                &args.room_id,
                &args.url,
                args.in_encrypted_rooms,
            )
            .await?;
            CommandOutput::json(&answer)
        })),
        "message_media_file" => Ok(Box::pin(async move {
            let args: MediaFileArgs = parse(call.args)?;
            let session = session_of(call.account()?)?;
            session.known_room(&args.room_id).await?;
            let source = media_source(&args.media_source, "media source")?;
            let request = FileRequest {
                source_json: args.media_source,
                source,
                file_name: args.file_name,
                mime_type: args.mime_type,
                declared_size: args.declared_size.filter(|size| *size > 0),
                size_limit: args.max_bytes,
                port: issuing_port_generation(),
            };
            CommandOutput::json(&session.media.media_file(request).await?)
        })),
        "message_media_file_release" => Ok(Box::pin(async move {
            let args: LeaseArgs = parse(call.args)?;
            session_of(call.account()?)?
                .media
                .release_media_file(args.lease);
            unit()
        })),
        "message_file_download" => Ok(Box::pin(async move {
            let args: FileDownloadArgs = parse(call.args)?;
            let session = session_of(call.account()?)?;
            let room_id = session.known_room(&args.room_id).await?;
            let source = media_source(&args.file_source, "file source")?;
            if args.destination_path.is_empty() {
                return Err(HubError::invalid("Invalid save location"));
            }
            let id = session.media.start_file_download(SaveRequest {
                room_id,
                media_source: args.file_source,
                source,
                destination: PathBuf::from(args.destination_path),
                file_name: args.file_name,
                declared_size: args.declared_size.filter(|size| *size > 0),
            });
            CommandOutput::json(&id)
        })),
        "save_file" => Ok(Box::pin(async move {
            let args: SaveFileArgs = parse(call.args)?;
            if args.destination_path.is_empty() {
                return Err(HubError::invalid("Invalid save location"));
            }
            session_of(call.account()?)?
                .media
                .save_file(PathBuf::from(args.destination_path), call.payload)
                .await
                .unit()
        })),
        "room_media_history" => Ok(Box::pin(async move {
            let args: RoomMediaHistoryArgs = parse(call.args)?;
            let session = session_of(call.account()?)?;
            let room_id = session.known_room(&args.room_id).await?;
            let page = session
                .media
                .room_media_history(&session.crypto, &room_id, args.from.as_deref(), args.limit)
                .await?;
            CommandOutput::json(&page)
        })),
        "transfer_list" => Ok(Box::pin(async move {
            let transfers = session_of(call.account()?)?.media.transfers();
            CommandOutput::json(&transfers)
        })),
        "transfer_dismiss" => Ok(Box::pin(async move {
            let args: TransferArgs = parse(call.args)?;
            session_of(call.account()?)?
                .media
                .dismiss_transfer(&args.transfer_id)
                .unit()
        })),
        "transfer_cancel" => Ok(Box::pin(async move {
            let args: TransferArgs = parse(call.args)?;
            let session = session_of(call.account()?)?;
            let cancelled = match session.media.upload_of_transfer(&args.transfer_id) {
                Some(message) => {
                    let messages = RoomMessages::new(session);
                    messages.cancel_upload(&message).await?
                }
                None => session.media.cancel_download(&args.transfer_id),
            };
            CommandOutput::json(&cancelled)
        })),
        "transfer_retry" => Ok(Box::pin(async move {
            let args: TransferArgs = parse(call.args)?;
            let session = session_of(call.account()?)?;
            match session.media.upload_of_transfer(&args.transfer_id) {
                Some(message) => RoomMessages::new(session)
                    .retry_upload(&args.transfer_id, &message)
                    .await
                    .unit(),
                None => session.media.retry_download(&args.transfer_id).unit(),
            }
        })),
        _ => Err(call),
    }
}

fn session_of(account: &Arc<Account>) -> Result<Arc<Session>, HubError> {
    account
        .session()
        .ok_or_else(|| HubError::new(ErrorCode::SessionEnded, "Not logged in"))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct MessageImageArgs {
    room_id: String,
    image_source: String,
    image_thumbnail_source: Option<String>,
    width: u32,
    height: u32,
    #[serde(default)]
    original: bool,
    #[serde(default)]
    animated: bool,
    #[serde(default)]
    refetch: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct LinkPreviewArgs {
    room_id: String,
    url: String,
    /// Whether the user lets messages in encrypted rooms have previews.
    in_encrypted_rooms: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct MxcImageArgs {
    url: String,
    width: u32,
    height: u32,
    #[serde(default)]
    original: bool,
    #[serde(default)]
    refetch: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct MediaFileArgs {
    room_id: String,
    media_source: String,
    file_name: Option<String>,
    mime_type: Option<String>,
    declared_size: Option<u64>,
    max_bytes: Option<u64>,
}

#[derive(Deserialize)]
struct LeaseArgs {
    lease: u64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct FileDownloadArgs {
    room_id: String,
    file_source: String,
    destination_path: String,
    file_name: String,
    declared_size: Option<u64>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RoomMediaHistoryArgs {
    room_id: String,
    from: Option<String>,
    limit: u32,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct TransferArgs {
    transfer_id: String,
}

/// The bytes to save are the command payload.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SaveFileArgs {
    destination_path: String,
}
