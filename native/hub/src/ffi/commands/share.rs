//! The commands of the share extension, which runs beside the app with no
//! account open: each says which data directory it means.

use super::Call;
use super::support::room_id;
use crate::ffi::events::emit_share_progress;
use meteor_dto::{
    HubResult, ShareAccountArgs, ShareAccountsData, ShareAvatarArgs, ShareCancelArgs,
    ShareFileArgs, ShareRoomsData, ShareScopeArgs, ShareSendArgs,
};
use meteor_matrix::media::VideoThumbnailFile;
use meteor_matrix::share::{self, ShareRequest, SharedFile, Shares};
use std::{
    path::PathBuf,
    sync::{Arc, LazyLock},
};

/// What the share extension's process has open, one like any process.
static SHARES: LazyLock<Shares> = LazyLock::new(Shares::default);

fn shared_file(args: ShareFileArgs) -> SharedFile {
    SharedFile {
        path: args.path,
        file_name: args.file_name,
        mime_type: args.mime_type,
        width: args.width.unwrap_or_default(),
        height: args.height.unwrap_or_default(),
        duration_millis: args.duration_millis,
        is_animated: args.is_animated,
        thumbnail: args.thumbnail.map(|thumbnail| VideoThumbnailFile {
            path: thumbnail.path,
            mime_type: thumbnail.mime_type,
            width: thumbnail.width,
            height: thumbnail.height,
        }),
    }
}

fn share_request(args: ShareSendArgs) -> HubResult<(PathBuf, ShareRequest)> {
    let room_id = room_id(&args.room_id)?;
    let request = ShareRequest {
        share_id: args.share_id,
        account_id: args.account_id,
        room_id,
        text: args.text,
        files: args.files.into_iter().map(shared_file).collect(),
    };
    Ok((args.data_dir, request))
}

pub(super) async fn share_accounts(
    _call: Call<'_>,
    args: ShareScopeArgs,
) -> HubResult<ShareAccountsData> {
    Ok(share::accounts(&args.data_dir).await?)
}

pub(super) async fn share_rooms(
    _call: Call<'_>,
    args: ShareAccountArgs,
) -> HubResult<ShareRoomsData> {
    Ok(share::rooms(&args.data_dir, &args.account_id).await?)
}

pub(super) async fn share_refresh_rooms(
    _call: Call<'_>,
    args: ShareAccountArgs,
) -> HubResult<ShareRoomsData> {
    Ok(SHARES
        .refresh_rooms(&args.data_dir, &args.account_id)
        .await?)
}

pub(super) async fn share_avatar(
    _call: Call<'_>,
    args: ShareAvatarArgs,
) -> HubResult<Option<String>> {
    let file = SHARES
        .avatar(&args.data_dir, &args.account_id, &args.url)
        .await?;
    Ok(file.map(|file| file.to_string_lossy().into_owned()))
}

pub(super) async fn share_send(_call: Call<'_>, args: ShareSendArgs) -> HubResult<()> {
    let (data_dir, request) = share_request(args)?;
    SHARES
        .send(&data_dir, request, Arc::new(emit_share_progress))
        .await?;
    Ok(())
}

pub(super) async fn share_cancel(_call: Call<'_>, args: ShareCancelArgs) -> HubResult<()> {
    SHARES.cancel(&args.share_id);
    Ok(())
}

pub(super) async fn share_close(_call: Call<'_>) -> HubResult<()> {
    SHARES.close().await;
    Ok(())
}
