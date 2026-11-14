//! The commands of the share extension, which runs beside the app with no
//! account open: each says which data directory it means.

use super::support::{parse, unit};
use super::{Call, Routed};
use crate::ffi::{events::emit_share_progress, runtime::CommandOutput};
use meteor_dto::{HubError, HubResult};
use meteor_matrix::media::VideoThumbnailFile;
use meteor_matrix::share::{self, ShareRequest, SharedFile, Shares};
use ruma::RoomId;
use serde::Deserialize;
use std::{
    path::PathBuf,
    sync::{Arc, LazyLock},
};

/// What the share extension's process has open, one like any process.
static SHARES: LazyLock<Shares> = LazyLock::new(Shares::default);

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ScopeArgs {
    data_dir: PathBuf,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct AccountArgs {
    data_dir: PathBuf,
    account_id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct AvatarArgs {
    data_dir: PathBuf,
    account_id: String,
    url: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ThumbnailArgs {
    path: PathBuf,
    mime_type: String,
    width: u32,
    height: u32,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct FileArgs {
    path: PathBuf,
    file_name: String,
    mime_type: String,
    #[serde(default)]
    width: u32,
    #[serde(default)]
    height: u32,
    duration_millis: Option<u64>,
    #[serde(default)]
    is_animated: bool,
    thumbnail: Option<ThumbnailArgs>,
}

impl From<FileArgs> for SharedFile {
    fn from(args: FileArgs) -> Self {
        Self {
            path: args.path,
            file_name: args.file_name,
            mime_type: args.mime_type,
            width: args.width,
            height: args.height,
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
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SendArgs {
    data_dir: PathBuf,
    share_id: String,
    account_id: String,
    room_id: String,
    text: Option<String>,
    #[serde(default)]
    files: Vec<FileArgs>,
}

impl SendArgs {
    fn request(self) -> HubResult<(PathBuf, ShareRequest)> {
        let room_id = RoomId::parse(&self.room_id)
            .map_err(|error| HubError::invalid(format!("Invalid room id: {error}")))?;
        let request = ShareRequest {
            share_id: self.share_id,
            account_id: self.account_id,
            room_id,
            text: self.text,
            files: self.files.into_iter().map(SharedFile::from).collect(),
        };
        Ok((self.data_dir, request))
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct CancelArgs {
    share_id: String,
}

pub(super) fn dispatch(call: Call<'_>) -> Routed<'_> {
    match call.name {
        "share_accounts" => Ok(Box::pin(async move {
            let args: ScopeArgs = parse(call.args)?;
            CommandOutput::json(&share::accounts(&args.data_dir).await?)
        })),
        "share_rooms" => Ok(Box::pin(async move {
            let args: AccountArgs = parse(call.args)?;
            CommandOutput::json(&share::rooms(&args.data_dir, &args.account_id).await?)
        })),
        "share_refresh_rooms" => Ok(Box::pin(async move {
            let args: AccountArgs = parse(call.args)?;
            CommandOutput::json(
                &SHARES
                    .refresh_rooms(&args.data_dir, &args.account_id)
                    .await?,
            )
        })),
        "share_avatar" => Ok(Box::pin(async move {
            let args: AvatarArgs = parse(call.args)?;
            let file = SHARES
                .avatar(&args.data_dir, &args.account_id, &args.url)
                .await?;
            CommandOutput::json(&file.map(|file| file.to_string_lossy().into_owned()))
        })),
        "share_send" => Ok(Box::pin(async move {
            let (data_dir, request) = parse::<SendArgs>(call.args)?.request()?;
            SHARES
                .send(&data_dir, request, Arc::new(emit_share_progress))
                .await?;
            unit()
        })),
        "share_cancel" => Ok(Box::pin(async move {
            let args: CancelArgs = parse(call.args)?;
            SHARES.cancel(&args.share_id);
            unit()
        })),
        "share_close" => Ok(Box::pin(async move {
            SHARES.close().await;
            unit()
        })),
        _ => Err(call),
    }
}
