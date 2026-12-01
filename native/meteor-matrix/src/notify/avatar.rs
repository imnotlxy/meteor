//! The room's picture for the platform's notification, kept as a file.

use crate::media::{AvatarReach, small_avatar};
use meteor_dto::{PushNotificationData, PushNotificationStatus};
use meteor_net::Net;
use ruma::OwnedMxcUri;
use std::{
    collections::{HashMap, HashSet},
    fs::File,
    io::{self, Write},
    path::{Path, PathBuf},
};
use tokio_util::sync::CancellationToken;

const AVATAR_SIDE: u32 = 128;
pub(crate) const AVATAR_CACHE_DIR: &str = "notification_avatars";
/// Pictures of 128 pixels stay well under 64 KiB, so this holds the cache to
/// some megabytes and still keeps the avatars of every room that notifies.
const MAX_KEPT_AVATARS: usize = 200;
const ASIDE_SUFFIX: &str = ".tmp";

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
    let cache = AvatarCache::of_app(app_dir);
    if let Some(path) = cache.found(avatar_url) {
        return Some(path);
    }
    let uri = OwnedMxcUri::from(avatar_url.to_owned());
    let bytes = small_avatar(net, &uri, AVATAR_SIDE, reach).await?;
    let png = tokio::task::spawn_blocking(move || as_png(bytes))
        .await
        .ok()??;
    cache.keep(avatar_url, &png)
}

/// The file of `avatar_url` if it is kept, without fetching it or counting
/// this as a use of it.
pub(crate) fn kept_avatar(app_dir: &Path, avatar_url: &str) -> Option<PathBuf> {
    let path = app_dir.join(AVATAR_CACHE_DIR).join(digest_name(avatar_url));
    path.is_file().then_some(path)
}

const PNG_SIGNATURE: &[u8] = b"\x89PNG\r\n\x1a\n";

/// More pixels than a picture drawn small has are not decoded for a
/// notification: what stayed as the server sent it is small, or an animation
/// of any size, which then goes without its picture.
const MAX_DECODED_PIXELS: u64 = (AVATAR_SIDE as u64 * 4) * (AVATAR_SIDE as u64 * 4);

/// A picture that was small enough to stay as the server sent it may be of
/// any kind, while a notification takes a file by what its name says it is:
/// every picture kept here is a PNG.
fn as_png(bytes: Vec<u8>) -> Option<Vec<u8>> {
    if bytes.starts_with(PNG_SIGNATURE) {
        return Some(bytes);
    }
    let (width, height) = image::ImageReader::new(io::Cursor::new(&bytes))
        .with_guessed_format()
        .ok()?
        .into_dimensions()
        .ok()?;
    if u64::from(width) * u64::from(height) > MAX_DECODED_PIXELS {
        return None;
    }
    let picture = image::load_from_memory(&bytes).ok()?;
    let mut png = Vec::new();
    picture
        .write_to(&mut io::Cursor::new(&mut png), image::ImageFormat::Png)
        .ok()?;
    Some(png)
}

/// The pictures of the device, not of an account: every account and every
/// process of the app (the notification and share extensions too) finds a
/// picture by the digest of its whole address, so a room's avatar is
/// downloaded once however many accounts are in it.
///
/// Every look at the directory holds its [`LOCK_FILE`], so a process finding,
/// writing or letting go of a picture sees what the others did before and
/// nothing they are doing. Holds the [`MAX_KEPT_AVATARS`] used last, in the
/// order of [`ORDER_FILE`], which counts every use up instead of reading the
/// clock: no clock set back or file time too coarse to tell two uses apart
/// changes which picture goes, and the one just written or found never does.
struct AvatarCache {
    dir: PathBuf,
    capacity: usize,
    #[cfg(test)]
    stops: tests::Stops,
}

/// Where a test can hold a cache, to have another one come in right there.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Stop {
    WaitingForLock,
    AsideCreated,
    Scanned,
}

const LOCK_FILE: &str = ".lock";
const ORDER_FILE: &str = ".order";

impl AvatarCache {
    fn of_app(app_dir: &Path) -> Self {
        Self {
            dir: app_dir.join(AVATAR_CACHE_DIR),
            capacity: MAX_KEPT_AVATARS,
            #[cfg(test)]
            stops: tests::Stops::default(),
        }
    }

    /// The file of `avatar_url`, if kept, now counted as the one used last.
    fn found(&self, avatar_url: &str) -> Option<PathBuf> {
        if !self.dir.is_dir() {
            return None;
        }
        let mut held = self.hold().ok()?;
        let name = digest_name(avatar_url);
        let path = self.dir.join(&name);
        if !path.is_file() {
            return None;
        }
        held.order.use_now(&name);
        // Only the order is lost if this fails; the picture is there to show.
        let _ = held.order.save(&self.dir);
        Some(path)
    }

    /// Written aside, so that whoever reads it at the same time gets all or
    /// nothing. Then makes room for it.
    fn keep(&self, avatar_url: &str, bytes: &[u8]) -> Option<PathBuf> {
        let mut held = self.hold().ok()?;
        let name = digest_name(avatar_url);
        let path = self.dir.join(&name);
        let aside = self.dir.join(format!("{name}{ASIDE_SUFFIX}"));
        let written = File::create(&aside)
            .and_then(|mut file| {
                self.reached(Stop::AsideCreated);
                file.write_all(bytes)
            })
            .and_then(|()| std::fs::rename(&aside, &path));
        if written.is_err() {
            let _ = std::fs::remove_file(&aside);
            return None;
        }
        held.order.use_now(&name);
        self.make_room(&mut held.order);
        let _ = held.order.save(&self.dir);
        Some(path)
    }

    /// Waits for whoever looks at the directory now.
    fn hold(&self) -> io::Result<Held> {
        std::fs::create_dir_all(&self.dir)?;
        let lock = File::options()
            .create(true)
            .truncate(false)
            .write(true)
            .open(self.dir.join(LOCK_FILE))?;
        self.reached(Stop::WaitingForLock);
        lock.lock()?;
        Ok(Held {
            _lock: lock,
            order: Order::read(&self.dir),
        })
    }

    /// Leaves only the pictures used last, which `kept`, used just now, is
    /// among. Anything else goes, such as an aside, which only a writer that
    /// never finished leaves behind.
    fn make_room(&self, order: &mut Order) {
        let Ok(entries) = std::fs::read_dir(&self.dir) else {
            return;
        };
        let mut pictures = Vec::new();
        for entry in entries.filter_map(Result::ok) {
            let name = entry.file_name();
            let name = name.to_str().unwrap_or_default().to_owned();
            if name == LOCK_FILE || name == ORDER_FILE {
                continue;
            }
            if is_digest_name(&name) {
                pictures.push((order.used(&name), name));
            } else {
                let _ = std::fs::remove_file(entry.path());
            }
        }
        self.reached(Stop::Scanned);
        order.forget_all_but(pictures.iter().map(|(_, name)| name.as_str()));
        let excess = pictures.len().saturating_sub(self.capacity);
        pictures.sort();
        for (_, name) in pictures.into_iter().take(excess) {
            let _ = std::fs::remove_file(self.dir.join(&name));
            order.forget(&name);
        }
    }

    #[cfg(test)]
    fn reached(&self, stop: Stop) {
        self.stops.reached(stop);
    }

    #[cfg(not(test))]
    fn reached(&self, _stop: Stop) {}
}

/// The directory as this process has it to itself.
struct Held {
    _lock: File,
    order: Order,
}

/// When each picture was used, as a count of the uses of all of them. A
/// picture missing from it counts as used before every other.
#[derive(Default)]
struct Order {
    uses: u64,
    used: HashMap<String, u64>,
}

impl Order {
    /// Starts over if unreadable: the pictures are then let go of in the
    /// order of their names, but still only as many as there is no room for.
    fn read(dir: &Path) -> Self {
        let text = std::fs::read_to_string(dir.join(ORDER_FILE)).unwrap_or_default();
        let mut lines = text.lines();
        let uses = lines
            .next()
            .and_then(|uses| uses.parse().ok())
            .unwrap_or_default();
        let used = lines
            .filter_map(|line| {
                let (used, name) = line.split_once(' ')?;
                Some((name.to_owned(), used.parse().ok()?))
            })
            .collect();
        Self { uses, used }
    }

    fn save(&self, dir: &Path) -> io::Result<()> {
        let mut text = format!("{}\n", self.uses);
        for (name, used) in &self.used {
            text.push_str(&format!("{used} {name}\n"));
        }
        let aside = dir.join(format!("{ORDER_FILE}{ASIDE_SUFFIX}"));
        std::fs::write(&aside, text)?;
        std::fs::rename(&aside, dir.join(ORDER_FILE))
    }

    fn use_now(&mut self, name: &str) {
        self.uses += 1;
        self.used.insert(name.to_owned(), self.uses);
    }

    fn used(&self, name: &str) -> u64 {
        self.used.get(name).copied().unwrap_or_default()
    }

    fn forget(&mut self, name: &str) {
        self.used.remove(name);
    }

    /// Of pictures that are gone, so that the order holds no more of them
    /// than the directory does.
    fn forget_all_but<'a>(&mut self, there: impl Iterator<Item = &'a str>) {
        let there: HashSet<&str> = there.collect();
        self.used.retain(|name, _| there.contains(name.as_str()));
    }
}

/// Says what every picture kept here is. Builds from before all of them
/// were PNGs named theirs by the digest alone, and those may be of any
/// kind: they are not found under these names, and go as anything else
/// that is no picture of the cache does.
const PICTURE_SUFFIX: &str = ".png";

fn digest_name(avatar_url: &str) -> String {
    use sha2::{Digest, Sha256};
    let digest: String = Sha256::digest(avatar_url.as_bytes())
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect();
    format!("{digest}{PICTURE_SUFFIX}")
}

fn is_digest_name(name: &str) -> bool {
    name.strip_suffix(PICTURE_SUFFIX).is_some_and(|digest| {
        digest.len() == 64
            && digest
                .bytes()
                .all(|byte| matches!(byte, b'0'..=b'9' | b'a'..=b'f'))
    })
}

#[cfg(test)]
mod tests {
    use super::{
        ASIDE_SUFFIX, AVATAR_CACHE_DIR, AvatarCache, MAX_KEPT_AVATARS, ORDER_FILE, Stop,
        cached_avatar, digest_name, is_digest_name,
    };
    use crate::media::{
        AvatarReach,
        test_server::{Content, Rig, camera_photo},
    };
    use crate::testing::scratch_dir;
    use serde_json::json;
    use std::{
        fs::File,
        path::{Path, PathBuf},
        sync::{Arc, Mutex, mpsc},
        time::{Duration, UNIX_EPOCH},
    };

    #[derive(Clone, Default)]
    pub(super) struct Stops(Option<Arc<dyn Fn(Stop) + Send + Sync>>);

    impl Stops {
        pub(super) fn reached(&self, stop: Stop) {
            if let Some(reached) = &self.0 {
                reached(stop);
            }
        }
    }

    fn cache(dir: &Path, capacity: usize) -> AvatarCache {
        AvatarCache {
            dir: dir.join(AVATAR_CACHE_DIR),
            capacity,
            stops: Stops::default(),
        }
    }

    fn stopping(
        dir: &Path,
        capacity: usize,
        reached: impl Fn(Stop) + Send + Sync + 'static,
    ) -> AvatarCache {
        AvatarCache {
            stops: Stops(Some(Arc::new(reached))),
            ..cache(dir, capacity)
        }
    }

    fn kept(cache: &AvatarCache, url: &str) -> PathBuf {
        match cache.keep(url, url.as_bytes()) {
            Some(path) => path,
            None => panic!("{url} was not kept"),
        }
    }

    fn holds(path: Option<&Path>, url: &str) -> bool {
        path.and_then(|path| std::fs::read(path).ok()).as_deref() == Some(url.as_bytes())
    }

    fn file_time(path: &Path, secs: u64) {
        let set = File::options()
            .write(true)
            .open(path)
            .and_then(|file| file.set_modified(UNIX_EPOCH + Duration::from_secs(secs)));
        assert!(set.is_ok(), "{set:?}");
    }

    fn names_in(cache: &AvatarCache) -> Vec<String> {
        let entries = std::fs::read_dir(&cache.dir).into_iter().flatten();
        let mut names: Vec<String> = entries
            .filter_map(Result::ok)
            .map(|entry| entry.file_name().to_string_lossy().into_owned())
            .filter(|name| is_digest_name(name))
            .collect();
        names.sort();
        names
    }

    enum Second {
        Waiting,
        Done,
    }

    /// Runs `first` until it reaches `stop`, then `second` on a cache of its
    /// own, which opens the directory's lock anew as another process does,
    /// and lets `first` go on once `second` waits for the directory or is
    /// done without it.
    fn race<A: Send, B: Send>(
        dir: &Path,
        capacity: usize,
        stop: Stop,
        first: impl FnOnce(&AvatarCache) -> A + Send,
        second: impl FnOnce(&AvatarCache) -> B + Send,
    ) -> (A, B) {
        let (paused, at_stop) = mpsc::channel();
        let (resume, resumed) = mpsc::channel::<()>();
        let resumed = Mutex::new(Some(resumed));
        let first_cache = stopping(dir, capacity, move |reached| {
            if reached != stop {
                return;
            }
            let waiting = resumed.lock().ok().and_then(|mut resumed| resumed.take());
            if let Some(resumed) = waiting {
                let _ = paused.send(());
                let _ = resumed.recv();
            }
        });
        let (told, news) = mpsc::channel();
        let waiting = told.clone();
        let second_cache = stopping(dir, capacity, move |reached| {
            if reached == Stop::WaitingForLock {
                let _ = waiting.send(Second::Waiting);
            }
        });
        std::thread::scope(|scope| {
            let first = scope.spawn(|| first(&first_cache));
            assert!(at_stop.recv().is_ok(), "the first never reached {stop:?}");
            let second = scope.spawn(move || {
                let done = second(&second_cache);
                let _ = told.send(Second::Done);
                done
            });
            assert!(matches!(news.recv(), Ok(Second::Waiting | Second::Done)));
            let _ = resume.send(());
            match (first.join(), second.join()) {
                (Ok(first), Ok(second)) => (first, second),
                _ => panic!("a racer panicked"),
            }
        })
    }

    #[test]
    fn addresses_that_differ_only_in_punctuation_keep_pictures_of_their_own() {
        let app = scratch_dir("notification-avatar-names");
        let cache = cache(&app, MAX_KEPT_AVATARS);
        let dashed = "mxc://example.org/a-b";
        let underscored = "mxc://example.org/a_b";

        let kept = cache.keep(dashed, dashed.as_bytes());

        assert_eq!(cache.found(underscored), None);
        assert_eq!(cache.found(dashed), kept);
        assert!(holds(kept.as_deref(), dashed));
        let name = cache.dir.join(digest_name("mxc://example.org/a/../b"));
        assert_eq!(name.parent(), Some(cache.dir.as_path()));
        assert!(
            name.file_name()
                .and_then(|name| name.to_str())
                .is_some_and(is_digest_name)
        );
    }

    #[test]
    fn a_full_cache_lets_go_of_the_pictures_used_longest_ago() {
        let app = scratch_dir("notification-avatar-capacity");
        let cache = cache(&app, 2);
        let found_since = kept(&cache, "mxc://example.org/found-since");
        kept(&cache, "mxc://example.org/not-found-since");
        assert_eq!(
            cache.found("mxc://example.org/found-since"),
            Some(found_since)
        );

        let new = cache.keep("mxc://example.org/new", b"mxc://example.org/new");

        assert_eq!(cache.found("mxc://example.org/not-found-since"), None);
        assert!(cache.found("mxc://example.org/found-since").is_some());
        assert!(holds(new.as_deref(), "mxc://example.org/new"));
        assert_eq!(names_in(&cache).len(), 2);
    }

    #[test]
    fn a_cache_with_room_keeps_every_picture() {
        let app = scratch_dir("notification-avatar-room");
        let cache = cache(&app, 3);
        for name in ["a", "b", "c"] {
            kept(&cache, &format!("mxc://example.org/{name}"));
        }

        assert_eq!(names_in(&cache).len(), 3);
    }

    /// Of two pictures, the one found since was used last, even though its
    /// file says it is older, or as old, which the names would then decide.
    #[test]
    fn uses_are_counted_up_whatever_the_clock_and_file_times_say() {
        for found_file_time in [0, 4_000_000_000] {
            let app = scratch_dir("notification-avatar-clock");
            let cache = cache(&app, 2);
            let mut urls = ["mxc://example.org/x", "mxc://example.org/y"];
            urls.sort_by_key(|url| digest_name(url));
            let [found_since, not_found_since] = urls;
            let found = kept(&cache, found_since);
            let not_found = kept(&cache, not_found_since);
            assert_eq!(cache.found(found_since), Some(found.clone()));
            file_time(&found, found_file_time);
            file_time(&not_found, 4_000_000_000);

            let new = cache.keep("mxc://example.org/new", b"mxc://example.org/new");

            assert!(holds(new.as_deref(), "mxc://example.org/new"));
            assert!(holds(Some(&found), found_since));
            assert!(!not_found.exists());
        }
    }

    #[test]
    fn the_picture_just_written_stays_when_its_order_was_lost() {
        let app = scratch_dir("notification-avatar-lost-order");
        let cache = cache(&app, 1);
        let mut urls = [
            "mxc://example.org/a",
            "mxc://example.org/b",
            "mxc://example.org/c",
        ];
        urls.sort_by_key(|url| digest_name(url));
        let [new, older @ ..] = urls;
        for url in older {
            kept(&cache, url);
        }
        let lost = std::fs::write(cache.dir.join(ORDER_FILE), "garbage");
        assert!(lost.is_ok(), "{lost:?}");

        let written = cache.keep(new, new.as_bytes());

        assert!(holds(written.as_deref(), new));
        assert_eq!(names_in(&cache).len(), 1);
    }

    #[test]
    fn a_picture_on_its_way_in_is_out_of_reach_of_another_making_room() {
        let app = scratch_dir("notification-avatar-aside-race");

        let (written, other) = race(
            &app,
            MAX_KEPT_AVATARS,
            Stop::AsideCreated,
            |cache| cache.keep("mxc://example.org/a", b"mxc://example.org/a"),
            |cache| cache.keep("mxc://example.org/b", b"mxc://example.org/b"),
        );

        assert!(holds(written.as_deref(), "mxc://example.org/a"));
        assert!(holds(other.as_deref(), "mxc://example.org/b"));
    }

    #[test]
    fn a_picture_found_while_another_makes_room_is_there_to_read() {
        let app = scratch_dir("notification-avatar-found-race");
        let cache = cache(&app, 2);
        kept(&cache, "mxc://example.org/oldest");
        kept(&cache, "mxc://example.org/newer");

        let (written, found) = race(
            &app,
            2,
            Stop::Scanned,
            |cache| cache.keep("mxc://example.org/new", b"mxc://example.org/new"),
            |cache| cache.found("mxc://example.org/oldest"),
        );

        assert!(holds(written.as_deref(), "mxc://example.org/new"));
        if found.is_some() {
            assert!(holds(found.as_deref(), "mxc://example.org/oldest"));
        }
        assert_eq!(names_in(&cache).len(), 2);
    }

    #[test]
    fn an_aside_a_writer_left_behind_is_cleared() {
        let app = scratch_dir("notification-avatar-asides");
        let cache = cache(&app, MAX_KEPT_AVATARS);
        let created = std::fs::create_dir_all(&cache.dir);
        assert!(created.is_ok(), "{created:?}");
        let left = cache.dir.join(format!("left{ASIDE_SUFFIX}"));
        let left_behind = std::fs::write(&left, b"crashed");
        assert!(left_behind.is_ok(), "{left_behind:?}");

        kept(&cache, "mxc://example.org/face");

        assert!(!left.exists());
    }

    #[test]
    fn pictures_named_by_their_address_by_earlier_builds_are_cleared() {
        let app = scratch_dir("notification-avatar-old-names");
        let cache = cache(&app, MAX_KEPT_AVATARS);
        let created = std::fs::create_dir_all(&cache.dir);
        assert!(created.is_ok(), "{created:?}");
        let old = cache.dir.join("example_org_face");
        let written = std::fs::write(&old, b"old");
        assert!(written.is_ok(), "{written:?}");

        kept(&cache, "mxc://example.org/face");

        assert!(!old.exists());
        assert_eq!(names_in(&cache).len(), 1);
    }

    /// The extension leaves the avatar out, and the app, which has the
    /// memory, puts the file where the extension finds it the next time.
    #[tokio::test(crate = "crate::testing::scoped")]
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
    fn picture(format: image::ImageFormat, side: u32) -> Vec<u8> {
        let mut bytes = Vec::new();
        let written = image::DynamicImage::new_rgb8(side, side)
            .write_to(&mut std::io::Cursor::new(&mut bytes), format);
        assert!(written.is_ok(), "{written:?}");
        bytes
    }

    /// A notification takes a picture by what its file's name says it is,
    /// and the app names them all PNG.
    #[test]
    fn every_picture_kept_is_a_png() {
        let png = picture(image::ImageFormat::Png, 8);
        let jpeg = picture(image::ImageFormat::Jpeg, 8);

        let from_jpeg = super::as_png(jpeg.clone());

        assert_eq!(super::as_png(png.clone()), Some(png));
        assert_ne!(from_jpeg.as_ref(), Some(&jpeg));
        assert!(from_jpeg.is_some_and(|bytes| bytes.starts_with(super::PNG_SIGNATURE)));
    }

    /// Builds before every picture was made a PNG kept small pictures as the
    /// server sent them, under the digest alone.
    #[tokio::test(crate = "crate::testing::scoped")]
    async fn a_picture_an_earlier_build_kept_as_it_came_is_fetched_anew_as_a_png() {
        let rig = Rig::start("notification-avatar-upgrade").await;
        let jpeg = picture(image::ImageFormat::Jpeg, 8);
        rig.server.serve("face", Content::bytes(jpeg.clone()));
        let app_dir = rig.path("app");
        let url = "mxc://localhost/face";
        let dir = app_dir.join(AVATAR_CACHE_DIR);
        let earlier = dir.join(digest_name(url).trim_end_matches(super::PICTURE_SUFFIX));
        let kept = std::fs::create_dir_all(&dir).and_then(|()| std::fs::write(&earlier, &jpeg));
        assert!(kept.is_ok(), "{kept:?}");

        assert_eq!(super::kept_avatar(&app_dir, url), None);
        let found = cached_avatar(rig.net(), &app_dir, url, AvatarReach::Picture).await;

        let Some(found) = found else {
            panic!("no picture");
        };
        assert_ne!(found, earlier);
        assert_eq!(
            found.extension().and_then(|kind| kind.to_str()),
            Some("png")
        );
        let bytes = std::fs::read(&found).unwrap_or_default();
        assert!(bytes.starts_with(super::PNG_SIGNATURE));
        assert!(!earlier.exists());
        assert_eq!(super::kept_avatar(&app_dir, url), Some(found));
    }

    #[test]
    fn what_is_no_picture_or_too_large_to_decode_is_not_kept() {
        let huge = picture(image::ImageFormat::Jpeg, super::AVATAR_SIDE * 5);

        assert_eq!(super::as_png(b"no picture".to_vec()), None);
        assert_eq!(super::as_png(huge), None);
    }
}
