use super::*;
use crate::testing::scratch_dir;
use std::time::Duration;

fn write_used_at(path: &Path, size: usize, used: SystemTime) {
    if let Err(error) = std::fs::write(path, vec![0u8; size]) {
        panic!("writing {path:?} failed: {error:?}");
    }
    if let Ok(file) = File::options().append(true).open(path) {
        let _ = file.set_modified(used);
    }
}

fn lease(cache: &DiskCache, path: &Path, port: Option<u32>) -> u64 {
    match cache.lease(path, port) {
        Ok(id) => id,
        Err(error) => panic!("leasing {path:?} failed: {error:?}"),
    }
}

#[test]
fn eviction_removes_the_least_recently_used_first() {
    let folder = scratch_dir("evict");
    let now = SystemTime::now();
    for (index, name) in ["old", "middle", "new"].into_iter().enumerate() {
        let used = now - Duration::from_secs(100 - index as u64 * 10);
        write_used_at(&folder.join(name), 10, used);
    }
    let cache = DiskCache::new(folder.to_path_buf(), 20);
    lease(&cache, &folder.join("old"), None);
    cache.evict();
    let exists = |name: &str| folder.join(name).exists();
    assert!(exists("old"), "the leased file is kept");
    assert!(!exists("middle"));
    assert!(exists("new"));
}

#[test]
fn what_a_failed_download_left_counts_and_goes_like_a_copy() {
    let folder = scratch_dir("evict-leftover");
    let now = SystemTime::now();
    let cache = Arc::new(DiskCache::new(folder.to_path_buf(), 30));
    let left = cache.partial_path_of("failed");
    let working = folder.join(format!("writing{TEMPORARY_MARKER}{WRITER_SUFFIX}.3"));
    let fetched = cache.fetched_path_of("running");
    write_used_at(&left, 25, now - Duration::from_secs(60));
    write_used_at(&working, 25, now - Duration::from_secs(50));
    write_used_at(&fetched, 25, now - Duration::from_secs(40));
    write_used_at(&folder.join("copy"), 10, now);
    let running = cache.reserve("running", 0, Wanted::ByNobody);
    assert!(running.is_some());

    cache.evict();

    assert!(!left.exists(), "35 bytes are more than the budget");
    assert!(folder.join("copy").exists());
    assert!(working.exists(), "its writer is still at it");
    assert!(fetched.exists(), "its download is still at it");

    drop(running);
    cache.make_room();
    assert!(!fetched.exists(), "nothing reserves it any more");
    assert!(folder.join("copy").exists());
}

#[test]
fn what_nobody_asked_for_never_reserves_more_than_the_budget_has_left() {
    let folder = scratch_dir("reserve");
    let cache = Arc::new(DiskCache::new(folder.to_path_buf(), 100));
    let Some(mut first) = cache.reserve("first", 60, Wanted::ByNobody) else {
        panic!("60 of 100 bytes were refused");
    };

    assert!(cache.reserve("second", 41, Wanted::ByNobody).is_none());
    let second = cache.reserve("second", 40, Wanted::ByNobody);
    assert!(second.is_some());
    assert_eq!(first.cover(61), Cover::Refused);
    assert_eq!(first.cover(50), Cover::Held);

    drop(second);
    assert_eq!(first.cover(100), Cover::Raised);
    assert!(cache.reserve("third", 1, Wanted::ByNobody).is_none());
}

#[test]
fn what_the_user_asked_for_is_reserved_beyond_the_budget() {
    let folder = scratch_dir("reserve-asked");
    let cache = Arc::new(DiskCache::new(folder.to_path_buf(), 100));
    let unasked = cache.reserve("unasked", 60, Wanted::ByNobody);
    assert!(unasked.is_some());

    let Some(mut asked) = cache.reserve("asked", 90, Wanted::ByTheUser) else {
        panic!("what the user asked for was refused");
    };
    assert_eq!(asked.cover(500), Cover::Raised);
    assert!(cache.lacks_room());

    assert!(
        cache.reserve("another", 1, Wanted::ByNobody).is_none(),
        "what was asked for holds the budget"
    );
    drop(asked);
    assert!(cache.reserve("another", 40, Wanted::ByNobody).is_some());
}

#[test]
fn copies_go_to_leave_room_for_what_is_reserved() {
    let folder = scratch_dir("reserve-room");
    let now = SystemTime::now();
    write_used_at(&folder.join("old"), 10, now - Duration::from_secs(60));
    write_used_at(&folder.join("new"), 10, now);
    let cache = Arc::new(DiskCache::new(folder.to_path_buf(), 25));
    cache.make_room();
    assert!(folder.join("old").exists(), "20 bytes fit the budget");

    let Some(mut reserved) = cache.reserve("coming", 5, Wanted::ByNobody) else {
        panic!("5 of 25 bytes were refused");
    };
    assert!(!cache.lacks_room());
    assert_eq!(reserved.cover(15), Cover::Raised);
    assert!(cache.lacks_room());
    cache.make_room();

    assert!(!folder.join("old").exists());
    assert!(folder.join("new").exists());
}

#[test]
fn a_leased_copy_outlasts_eviction_until_it_is_released() {
    let folder = scratch_dir("evict-leased");
    let now = SystemTime::now();
    write_used_at(&folder.join("playing"), 10, now - Duration::from_secs(3600));
    write_used_at(&folder.join("fetched"), 10, now);
    let cache = DiskCache::new(folder.to_path_buf(), 10);
    let playing = lease(&cache, &folder.join("playing"), None);
    lease(&cache, &folder.join("fetched"), None);

    cache.evict();
    assert!(
        folder.join("playing").exists(),
        "a player may not have opened it yet"
    );

    cache.release(playing);
    cache.evict();
    assert!(!folder.join("playing").exists());
    assert!(folder.join("fetched").exists());
}

#[test]
fn a_new_isolate_voids_the_leases_of_the_one_before() {
    let folder = scratch_dir("evict-isolate");
    let now = SystemTime::now();
    write_used_at(&folder.join("before"), 10, now - Duration::from_secs(60));
    write_used_at(&folder.join("now"), 10, now);
    let cache = DiskCache::new(folder.to_path_buf(), 10);
    lease(&cache, &folder.join("before"), Some(1));

    lease(&cache, &folder.join("now"), Some(2));
    cache.evict();
    assert!(
        !folder.join("before").exists(),
        "nothing is left to release the old isolate's lease"
    );
    assert!(folder.join("now").exists());

    assert!(
        cache.lease(&folder.join("now"), Some(1)).is_err(),
        "a command of the old isolate finishing late takes no lease"
    );
}

#[test]
fn growing_past_the_budget_makes_room_and_counts_what_is_left() {
    let folder = scratch_dir("evict-grown");
    let now = SystemTime::now();
    write_used_at(&folder.join("old"), 10, now - Duration::from_secs(60));
    write_used_at(&folder.join("new"), 10, now);
    let cache = DiskCache::new(folder.to_path_buf(), 15);

    cache.grew_by(10);
    assert!(!folder.join("old").exists());

    write_used_at(&folder.join("small"), 4, now);
    cache.grew_by(4);
    assert!(folder.join("new").exists(), "14 bytes fit the budget");
    assert!(folder.join("small").exists());
}

#[test]
fn a_stored_copy_reads_back_and_leaves_no_partial_file() {
    let folder = scratch_dir("store");
    let cache = DiskCache::new(folder.join("copies"), 100);
    if let Err(error) = cache.store("name", b"bytes") {
        panic!("{error}");
    }
    assert_eq!(cache.read("name").as_deref(), Some(&b"bytes"[..]));
    assert!(!cache.partial_path_of("name").exists());
    cache.remove("name");
    assert_eq!(cache.read("name"), None);
}

#[test]
fn leftovers_of_a_download_go_and_finished_copies_stay() {
    let folder = scratch_dir("leftovers");
    let cache = DiskCache::new(folder.to_path_buf(), 100);
    for path in [
        cache.partial_path_of("a"),
        cache.decrypted_path_of("a"),
        cache.path_of("b"),
    ] {
        write_used_at(&path, 1, SystemTime::now());
    }
    cache.remove_partial_files();
    assert!(!cache.partial_path_of("a").exists());
    assert!(!cache.decrypted_path_of("a").exists());
    assert!(cache.path_of("b").exists());
}

#[cfg(unix)]
#[test]
fn the_cache_is_private_to_the_user() {
    use std::os::unix::fs::PermissionsExt;
    meteor_net::testing::let_others_read_new_files();
    let root = scratch_dir("private");
    let folder = root.join("device");
    if let Err(error) = std::fs::create_dir(&folder) {
        panic!("creating {folder:?} failed: {error:?}");
    }
    let _ = std::fs::set_permissions(&folder, std::fs::Permissions::from_mode(0o755));
    if let Err(error) = create_private_folder(&folder) {
        panic!("preparing the cache failed: {error:?}");
    }
    let mode = |path: &Path| {
        std::fs::metadata(path)
            .map(|metadata| metadata.permissions().mode() & 0o777)
            .unwrap_or_default()
    };
    assert_eq!(mode(&folder), 0o700);

    let file = folder.join("copy");
    if let Err(error) = create_private_file(&file) {
        panic!("creating the copy failed: {error:?}");
    }
    assert_eq!(mode(&file), 0o600);
    let target = root.join("elsewhere");
    let link = folder.join("planted");
    if let Err(error) = std::os::unix::fs::symlink(&target, &link) {
        panic!("planting the link failed: {error:?}");
    }
    assert!(create_private_file(&link).is_err());
    assert!(!target.exists(), "the write followed a planted link");
}

fn must<T>(result: io::Result<T>) -> T {
    match result {
        Ok(value) => value,
        Err(error) => panic!("{error:?}"),
    }
}

#[test]
fn a_writer_overtaken_halfway_publishes_nothing_of_the_other() {
    let folder = scratch_dir("store-overtaken");
    let cache = DiskCache::new(folder.to_path_buf(), 1024);
    let mut first = must(cache.writer("name"));
    must(first.write(b"first "));
    let mut second = must(cache.writer("name"));
    must(second.write(b"seco"));

    must(first.write(b"whole"));
    must(first.publish());
    assert_eq!(cache.read("name"), Some(b"first whole".to_vec()));

    must(second.write(b"nd whole"));
    must(second.publish());
    assert_eq!(cache.read("name"), Some(b"second whole".to_vec()));
    let left = must(std::fs::read_dir(&*folder)).count();
    assert_eq!(left, 1, "nothing but the copy stays");
}

#[test]
fn a_writer_that_never_finishes_takes_only_its_own_file_along() {
    let folder = scratch_dir("store-abandoned");
    let cache = DiskCache::new(folder.to_path_buf(), 1024);
    let mut abandoned = must(cache.writer("name"));
    must(abandoned.write(b"half"));
    must(cache.store("name", b"whole"));

    drop(abandoned);

    assert_eq!(cache.read("name"), Some(b"whole".to_vec()));
    assert_eq!(must(std::fs::read_dir(&*folder)).count(), 1);
}

#[test]
fn what_a_crash_left_under_a_writers_number_stops_nobody() {
    let folder = scratch_dir("store-after-crash");
    let left = folder.join(format!("name{TEMPORARY_MARKER}{WRITER_SUFFIX}.0"));
    must(std::fs::write(&left, b"left by a crash"));
    let cache = DiskCache::new(folder.to_path_buf(), 1024);

    must(cache.store("name", b"whole"));

    assert_eq!(cache.read("name"), Some(b"whole".to_vec()));
    cache.remove_partial_files();
    assert!(!left.exists());
    assert_eq!(cache.read("name"), Some(b"whole".to_vec()));
}

#[test]
fn copies_whose_extension_looks_temporary_are_copies() {
    let folder = scratch_dir("evict-part-extension");
    let now = SystemTime::now();
    let cache = DiskCache::new(folder.to_path_buf(), 9);
    cache.remove_partial_files();
    let part = folder.join("aa.part");
    let partial = folder.join("bb.partial");
    write_used_at(&part, 8, now - Duration::from_secs(60));
    write_used_at(&partial, 8, now - Duration::from_secs(30));
    cache.remove_partial_files();
    assert!(part.exists() && partial.exists(), "neither is a leftover");
    let Ok(lease) = cache.lease(&part, None) else {
        panic!("no lease");
    };

    cache.evict();
    assert!(part.exists(), "it is leased");
    assert!(!partial.exists(), "it counts against the budget");

    cache.release(lease);
    cache.set_budget(5);
    cache.evict();
    assert!(!part.exists());
}

#[test]
fn eviction_leaves_a_leased_file_alone_whatever_its_name() {
    let folder = scratch_dir("evict-leased-leftover");
    let cache = DiskCache::new(folder.to_path_buf(), 0);
    let left = cache.partial_path_of("gone");
    write_used_at(&left, 8, SystemTime::now());
    let Ok(lease) = cache.lease(&left, None) else {
        panic!("no lease");
    };

    cache.evict();
    assert!(left.exists());

    cache.release(lease);
    cache.evict();
    assert!(!left.exists());
}

/// How a download that was reserved for ends while an eviction that
/// counted the folder before waits.
#[derive(Clone, Copy)]
enum Ending {
    Landed,
    LeftWhatItGot,
}

async fn an_eviction_that_counted_before_a_download_ended(ending: Ending) {
    use crate::crypto::pause;

    let folder = scratch_dir("evict-stale-count");
    let now = SystemTime::now();
    write_used_at(&folder.join("old"), 40, now - Duration::from_secs(60));
    let cache = Arc::new(DiskCache::new(folder.to_path_buf(), 100));
    let Some(reserved) = cache.reserve("new", 50, Wanted::ByTheUser) else {
        panic!("what the user asked for was refused");
    };
    let got = match ending {
        Ending::Landed => cache.fetched_path_of("new"),
        Ending::LeftWhatItGot => cache.partial_path_of("new"),
    };
    write_used_at(&got, 50, now);

    let counted = pause::arm(EVICTION_COUNTED);
    let first = tokio::task::spawn_blocking({
        let cache = cache.clone();
        move || cache.make_room()
    });
    counted.until_arrived().await;
    let ended = tokio::task::spawn_blocking({
        let cache = cache.clone();
        move || match ending {
            Ending::Landed => {
                assert!(std::fs::rename(got, cache.path_of("new")).is_ok());
                drop(reserved);
                cache.grew_by(50);
            }
            Ending::LeftWhatItGot => drop(reserved),
        }
    })
    .await;
    assert!(ended.is_ok());
    counted.release();
    assert!(first.await.is_ok());

    let next = cache.reserve("next", 20, Wanted::ByNobody);
    assert!(next.is_some());
    assert!(cache.lacks_room(), "90 bytes are in the folder, not 40");
    assert!(
        tokio::task::spawn_blocking({
            let cache = cache.clone();
            move || cache.make_room()
        })
        .await
        .is_ok()
    );
    assert!(!folder.join("old").exists());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_eviction_that_counted_before_a_download_landed_counts_again() {
    an_eviction_that_counted_before_a_download_ended(Ending::Landed).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_eviction_that_counted_before_a_download_failed_counts_again() {
    an_eviction_that_counted_before_a_download_ended(Ending::LeftWhatItGot).await;
}

#[test]
fn what_earlier_builds_left_goes_on_the_first_start_only() {
    let root = scratch_dir("evict-old-leftovers");
    let folder = root.join("files");
    assert!(std::fs::create_dir_all(&folder).is_ok());
    let now = SystemTime::now();
    for name in [
        "aa",
        "aa.mp4.part",
        "bb.part.fetched",
        "cc.part.plain",
        "dd.part.7",
    ] {
        write_used_at(&folder.join(name), 4, now);
    }
    let cache = DiskCache::new(folder.clone(), 100);
    let Ok(lease) = cache.lease(&folder.join("ee.part"), None) else {
        panic!("no lease");
    };
    write_used_at(&folder.join("ee.part"), 4, now);

    cache.remove_partial_files();
    let mut left: Vec<_> = std::fs::read_dir(&folder)
        .into_iter()
        .flatten()
        .flatten()
        .map(|entry| entry.file_name().to_string_lossy().into_owned())
        .collect();
    left.sort();
    assert_eq!(left, ["aa", "ee.part"], "a leased copy stays");

    cache.release(lease);
    write_used_at(&folder.join("ff.part"), 4, now);
    cache.remove_partial_files();
    assert!(folder.join("ee.part").exists());
    assert!(folder.join("ff.part").exists());
}
