//! The room's picture for the platform's notification, kept as a file.

use crate::media::{AvatarReach, small_avatar};
use meteor_dto::{PushNotificationData, PushNotificationStatus};
use meteor_net::Net;
use ruma::OwnedMxcUri;
use std::path::{Path, PathBuf};
use tokio_util::sync::CancellationToken;

const AVATAR_SIDE: u32 = 128;
const AVATAR_CACHE_DIR: &str = "notification_avatars";

/// Fills in `room_avatar_path`. Pictures go by their address in the app's
/// directory, so a room costs one download until its avatar changes. It is
/// decoration: with `cancel` the notification goes out without it, as it
/// does when `reach` does not get to it.
pub(super) async fn attach_room_avatar(
    net: &Net,
    app_dir: &Path,
    data: &mut PushNotificationData,
    cancel: &CancellationToken,
    reach: AvatarReach,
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
    let caching = cached_avatar(net, app_dir, avatar_url, reach);
    if let Some(Some(path)) = cancel.run_until_cancelled(caching).await {
        data.room_avatar_path = Some(path.to_string_lossy().into_owned());
    }
}

/// A small picture of `avatar_url` as a file in the app's directory, fetched
/// unless it is there. `None` if it can't be had.
pub(crate) async fn cached_avatar(
    net: &Net,
    app_dir: &Path,
    avatar_url: &str,
    reach: AvatarReach,
) -> Option<PathBuf> {
    let cache_dir = app_dir.join(AVATAR_CACHE_DIR);
    let path = cache_dir.join(cache_file_name(avatar_url));
    if path.is_file() {
        return Some(path);
    }
    let uri = OwnedMxcUri::from(avatar_url.to_owned());
    let bytes = small_avatar(net, &uri, AVATAR_SIDE, reach).await?;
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
    use super::{cache_file_name, cached_avatar};
    use crate::media::{
        AvatarReach,
        test_server::{Content, Rig, camera_photo},
    };
    use serde_json::json;

    #[test]
    fn a_cached_avatar_is_named_after_its_address_without_any_path() {
        assert_eq!(
            cache_file_name("mxc://example.org/a/../b"),
            "example_org_a____b"
        );
    }

    /// The extension leaves the avatar out, and the app, which has the
    /// memory, puts the file where the extension finds it the next time.
    #[tokio::test]
    async fn only_a_process_with_room_for_it_fetches_a_whole_photo_to_keep_it_small() {
        let rig = Rig::start("notification-avatar").await;
        rig.server.serve("face", Content::bytes(camera_photo()));
        let no_thumbnail = || {
            let none = json!({ "errcode": "M_NOT_FOUND", "error": "no thumbnail" });
            rig.server.fail_next("/thumbnail/", "404 Not Found", none);
        };
        let app_dir = rig.path("app");
        let url = "mxc://localhost/face";

        no_thumbnail();
        let extension = AvatarReach::SmallThumbnail;
        let in_extension = cached_avatar(rig.net(), &app_dir, url, extension).await;
        let downloads_of_extension = rig.server.count("/download/");
        no_thumbnail();
        let in_app = cached_avatar(rig.net(), &app_dir, url, AvatarReach::Picture).await;
        let found = cached_avatar(rig.net(), &app_dir, url, extension).await;

        assert_eq!(in_extension, None);
        assert_eq!(downloads_of_extension, 0);
        let kept = in_app.as_deref().map(std::fs::metadata);
        let Some(Ok(kept)) = kept else {
            panic!("{kept:?}");
        };
        assert!(kept.len() < 64 << 10, "{}", kept.len());
        assert_eq!(found, in_app);
        assert_eq!(rig.server.count("/thumbnail/"), 2);
        assert_eq!(rig.server.count("/download/"), 1);
    }
}
