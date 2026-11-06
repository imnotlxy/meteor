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
    let partial = format!("x{PARTIAL_MARKER}");
    if let Err(error) = std::fs::write(folder.join(&partial), [0u8; 50]) {
        panic!("writing the partial file failed: {error:?}");
    }
    let cache = DiskCache::new(folder.to_path_buf(), 20);
    lease(&cache, &folder.join("old"), None);
    cache.evict();
    let exists = |name: &str| folder.join(name).exists();
    assert!(exists("old"), "the leased file is kept");
    assert!(!exists("middle"));
    assert!(exists("new"));
    assert!(exists(&partial), "partial files are not counted");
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
    let left = folder.join(format!("name{PARTIAL_MARKER}.0"));
    must(std::fs::write(&left, b"left by a crash"));
    let cache = DiskCache::new(folder.to_path_buf(), 1024);

    must(cache.store("name", b"whole"));

    assert_eq!(cache.read("name"), Some(b"whole".to_vec()));
    cache.remove_partial_files();
    assert!(!left.exists());
    assert_eq!(cache.read("name"), Some(b"whole".to_vec()));
}
