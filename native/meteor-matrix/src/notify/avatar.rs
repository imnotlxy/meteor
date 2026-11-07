//! The room's picture for the platform's notification, kept as a file.

use crate::media::thumbnail_bytes;
use meteor_dto::{PushNotificationData, PushNotificationStatus};
use meteor_net::Net;
use ruma::OwnedMxcUri;
use std::path::Path;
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
    let cache_dir = app_dir.join(AVATAR_CACHE_DIR);
    let path = cache_dir.join(cache_file_name(avatar_url));
    if path.is_file() {
        data.room_avatar_path = Some(path.to_string_lossy().into_owned());
        return;
    }
    let uri = OwnedMxcUri::from(avatar_url.to_owned());
    let downloading = thumbnail_bytes(net, &uri, AVATAR_THUMBNAIL_SIZE);
    let Some(Some(bytes)) = cancel.run_until_cancelled(downloading).await else {
        return;
    };
    if std::fs::create_dir_all(&cache_dir).is_err() {
        return;
    }
    // Written aside, so that a notification at the same time gets all or nothing.
    let aside = path.with_extension("tmp");
    if std::fs::write(&aside, &bytes).is_ok() && std::fs::rename(&aside, &path).is_ok() {
        data.room_avatar_path = Some(path.to_string_lossy().into_owned());
    }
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
