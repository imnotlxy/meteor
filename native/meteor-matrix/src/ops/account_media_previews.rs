//! The account's MSC4278 media preview settings; see
//! `crate::rooms::media_previews` for how they are read.

use super::{
    account_data::{fetched_account_data_if_any, save_account_data},
    support::session_of,
};
use crate::accounts::Account;
use crate::error::OpError;
use crate::rooms::media_previews::{
    self, MEDIA_PREVIEW_CONFIG, MediaPreviewConfig, UNSTABLE_MEDIA_PREVIEW_CONFIG,
};
use crate::runtime::Session;
use meteor_dto::{MediaPreviewConfigData, MediaPreviewsData};
use serde_json::{Value, json};

pub async fn media_preview_config(account: &Account) -> Result<MediaPreviewConfigData, OpError> {
    Ok(stored_media_preview_config(&*session_of(account)?).await)
}

/// What sync last stored; the defaults when that cannot be read.
pub(super) async fn stored_media_preview_config(session: &Session) -> MediaPreviewConfigData {
    let config = session.store.read(media_previews::global).await;
    config.unwrap_or_default().applied()
}

/// Changes what is `Some` and keeps every other field of each copy as the
/// server has it now, also the fields other clients put there. Like Element,
/// this writes the unstable type; a stable copy that some client wrote would
/// hide that change, so it gets the same change. An unstable copy starts from
/// the stable one, which is what the user saw. Nothing is written unless both
/// could be read. The settings show the change when sync brings it back.
pub async fn set_media_preview_config(
    account: &Account,
    media_previews: Option<MediaPreviewsData>,
    hides_invite_avatars: Option<bool>,
) -> Result<(), OpError> {
    let session = session_of(account)?;
    let _edit = session.account.edits.lock().await;
    let stable = fetched_account_data_if_any(account, &session, MEDIA_PREVIEW_CONFIG).await?;
    let unstable =
        fetched_account_data_if_any(account, &session, UNSTABLE_MEDIA_PREVIEW_CONFIG).await?;
    let change = MediaPreviewConfig {
        media_previews,
        hides_invite_avatars,
    };
    let changed = |content: Option<&Value>| {
        let mut content = content.cloned().unwrap_or_else(|| json!({}));
        change.write_into(&mut content);
        content
    };
    let unstable = changed(unstable.as_ref().or(stable.as_ref()));
    save_account_data(account, &session, UNSTABLE_MEDIA_PREVIEW_CONFIG, &unstable).await?;
    if let Some(stable) = stable {
        let stable = changed(Some(&stable));
        save_account_data(account, &session, MEDIA_PREVIEW_CONFIG, &stable).await?;
    }
    Ok(())
}

#[cfg(test)]
#[path = "account_media_previews_tests.rs"]
mod tests;
