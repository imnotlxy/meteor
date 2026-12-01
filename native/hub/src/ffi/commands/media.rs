//! The commands of the media domain.

use super::Call;
use super::support::Bytes;
use crate::ffi::runtime::issuing_port_generation;
use meteor_dto::HubResult;
use meteor_dto::{
    FileDownloadArgs, HubError, LeaseArgs, LinkPreviewAnswerData, LinkPreviewArgs, MediaFileArgs,
    MediaFileLease, MessageImageArgs, MxcImageArgs, RoomMediaHistoryArgs, RoomMediaHistoryPageData,
    SaveFileArgs, TransferArgs, TransferData,
};
use meteor_matrix::{
    media::{FileRequest, MessageImageFormat, SaveRequest, media_source},
    send::RoomMessages,
};
use std::path::PathBuf;

pub(super) async fn message_image(call: Call<'_>, args: MessageImageArgs) -> HubResult<Bytes> {
    let session = call.session()?;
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
    Ok(session
        .media
        .message_image(source, thumbnail_source, format, args.refetch)
        .await
        .map(Bytes)?)
}

pub(super) async fn mxc_image(call: Call<'_>, args: MxcImageArgs) -> HubResult<Bytes> {
    let session = call.session()?;
    Ok(session
        .media
        .mxc_image(
            &args.url,
            args.width,
            args.height,
            args.original,
            args.refetch,
        )
        .await
        .map(Bytes)?)
}

pub(super) async fn link_preview(
    call: Call<'_>,
    args: LinkPreviewArgs,
) -> HubResult<LinkPreviewAnswerData> {
    let answer = meteor_matrix::ops::link_preview(
        call.account()?,
        &args.room_id,
        &args.url,
        args.in_encrypted_rooms,
    )
    .await?;
    Ok(answer)
}

pub(super) async fn message_media_file(
    call: Call<'_>,
    args: MediaFileArgs,
) -> HubResult<MediaFileLease> {
    let session = call.session()?;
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
    Ok(session.media.media_file(request).await?)
}

pub(super) async fn message_media_file_release(call: Call<'_>, args: LeaseArgs) -> HubResult<()> {
    call.session()?.media.release_media_file(args.lease);
    Ok(())
}

pub(super) async fn message_file_download(
    call: Call<'_>,
    args: FileDownloadArgs,
) -> HubResult<String> {
    let session = call.session()?;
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
    Ok(id)
}

pub(super) async fn save_file(call: Call<'_>, args: SaveFileArgs) -> HubResult<()> {
    if args.destination_path.is_empty() {
        return Err(HubError::invalid("Invalid save location"));
    }
    Ok(call
        .session()?
        .media
        .save_file(PathBuf::from(args.destination_path), call.payload)
        .await?)
}

pub(super) async fn room_media_history(
    call: Call<'_>,
    args: RoomMediaHistoryArgs,
) -> HubResult<RoomMediaHistoryPageData> {
    let session = call.session()?;
    let room_id = session.known_room(&args.room_id).await?;
    let page = session
        .media
        .room_media_history(&session.crypto, &room_id, args.from.as_deref(), args.limit)
        .await?;
    Ok(page)
}

pub(super) async fn transfer_list(call: Call<'_>) -> HubResult<Vec<TransferData>> {
    let transfers = call.session()?.media.transfers();
    Ok(transfers)
}

pub(super) async fn transfer_dismiss(call: Call<'_>, args: TransferArgs) -> HubResult<()> {
    Ok(call.session()?.media.dismiss_transfer(&args.transfer_id)?)
}

pub(super) async fn transfer_cancel(call: Call<'_>, args: TransferArgs) -> HubResult<bool> {
    let session = call.session()?;
    let cancelled = match session.media.upload_of_transfer(&args.transfer_id) {
        Some(message) => {
            let messages = RoomMessages::new(session);
            messages.cancel_upload(&message).await?
        }
        None => session.media.cancel_download(&args.transfer_id),
    };
    Ok(cancelled)
}

pub(super) async fn transfer_retry(call: Call<'_>, args: TransferArgs) -> HubResult<()> {
    let session = call.session()?;
    match session.media.upload_of_transfer(&args.transfer_id) {
        Some(message) => Ok(RoomMessages::new(session)
            .retry_upload(&args.transfer_id, &message)
            .await?),
        None => Ok(session.media.retry_download(&args.transfer_id)?),
    }
}
