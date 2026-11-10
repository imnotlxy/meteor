//! The room's picture for the platform's notification, kept as a file.

use crate::media::thumbnail_bytes;
use meteor_dto::{PushNotificationData, PushNotificationStatus};
use meteor_net::Net;
use ruma::OwnedMxcUri;
use std::path::{Path, PathBuf};
use tokio_util::sync::CancellationToken;

const AVATAR_THUMBNAIL_SIZE: u32 = 128;
const AVATAR_CACHE_DIR: &str = "notification_avatars";

/// Fills in `room_avatar_path`. Thumbnails go by their address in the app's
/// directory, so a room costs one download until its avatar changes. It is
/// decoration: with `cancel` the notification goes out without it.
pub(super) async fn attach_room_avatar(
    net: &Net,
    app_dir: &Path,
    data: &mut PushNotificationData,
    cancel: &CancellationToken,
) {
    if data.status != PushNotificationStatus::Event {
        return;
    }
    let Some(avatar_url) = data
        .room_avatar_url
        .as_deref()
        .filter(|url| !url.is_empty())
    else {
        return;
    };
    let caching = cached_avatar(net, app_dir, avatar_url);
    if let Some(Some(path)) = cancel.run_until_cancelled(caching).await {
        data.room_avatar_path = Some(path.to_string_lossy().into_owned());
    }
}

/// The thumbnail of `avatar_url` as a file in the app's directory, fetched
/// unless it is there. `None` if it can't be had.
pub(crate) async fn cached_avatar(net: &Net, app_dir: &Path, avatar_url: &str) -> Option<PathBuf> {
    let cache_dir = app_dir.join(AVATAR_CACHE_DIR);
    let path = cache_dir.join(cache_file_name(avatar_url));
    if path.is_file() {
        return Some(path);
    }
    let uri = OwnedMxcUri::from(avatar_url.to_owned());
    let bytes = thumbnail_bytes(net, &uri, AVATAR_THUMBNAIL_SIZE).await?;
    std::fs::create_dir_all(&cache_dir).ok()?;
    // Written aside, so that whoever reads it at the same time gets all or
    // nothing. Aside under a name of this process, as another may fetch it too.
    let aside = path.with_extension(format!("{}.tmp", std::process::id()));
    let written = std::fs::write(&aside, &bytes).and_then(|()| std::fs::rename(&aside, &path));
    if written.is_err() {
        let _ = std::fs::remove_file(&aside);
        return None;
    }
    Some(path)
}

fn cache_file_name(avatar_url: &str) -> String {
    avatar_url
        .trim_start_matches("mxc://")
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() { c } else { '_' })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::cache_file_name;

    #[test]
    fn a_cached_avatar_is_named_after_its_address_without_any_path() {
        assert_eq!(
            cache_file_name("mxc://example.org/a/../b"),
            "example_org_a____b"
        );
    }
}
