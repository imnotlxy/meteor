//! The session file on its own: the format main wrote, and what writes do to
//! the tokens they replace. Each golden file is what the writer of
//! `72c40d50` put on disk.

use super::{
    DiskFiles, SESSION_FILE, SESSION_LOCK_FILE, SessionFiles, SessionMeta, SessionStore,
    SessionTokens, StoredAuthSession, StoredSession, TokenAdoption, UserSession, replace_durably,
    replaced_tokens_after_writing,
};
use crate::testing::scratch_dir;
use ruma::{owned_device_id, owned_user_id};
use std::{
    cell::RefCell,
    collections::HashSet,
    fs::{self, File, TryLockError},
    io,
    path::Path,
    sync::{Arc, Barrier},
};

const GOLDEN_FILES: [(&str, &str); 6] = [
    ("matrix", include_str!("../tests/fixtures/matrix.json")),
    (
        "matrix_refresh",
        include_str!("../tests/fixtures/matrix_refresh.json"),
    ),
    (
        "matrix_replaced",
        include_str!("../tests/fixtures/matrix_replaced.json"),
    ),
    ("oauth", include_str!("../tests/fixtures/oauth.json")),
    (
        "oauth_no_refresh",
        include_str!("../tests/fixtures/oauth_no_refresh.json"),
    ),
    (
        "oauth_replaced",
        include_str!("../tests/fixtures/oauth_replaced.json"),
    ),
];

fn tokens(access: &str, refresh: &str) -> SessionTokens {
    SessionTokens {
        access_token: access.to_owned(),
        refresh_token: Some(refresh.to_owned()),
        access_token_expiry: None,
    }
}

fn session_of(user: &str, current: SessionTokens) -> StoredAuthSession {
    let user_id = match ruma::UserId::parse(user) {
        Ok(user_id) => user_id,
        Err(error) => panic!("{user} is no user ID: {error}"),
    };
    StoredAuthSession::OAuth {
        client_id: "meteor".to_owned(),
        user_session: UserSession {
            meta: SessionMeta {
                user_id,
                device_id: owned_device_id!("DEVICE"),
            },
            tokens: current,
        },
    }
}

fn stored(current: SessionTokens, replaced_tokens: Option<SessionTokens>) -> StoredSession {
    StoredSession {
        homeserver_url: "http://127.0.0.1:1".to_owned(),
        session: session_of("@me:localhost", current),
        replaced_tokens,
        refresh_in_flight: None,
    }
}

fn store_at(dir: &Path, session: &StoredSession) -> SessionStore {
    let store = SessionStore::at(dir);
    let written = store.write(session);
    assert!(written.is_ok(), "{written:?}");
    store
}

fn stored_tokens(store: &SessionStore) -> (Option<SessionTokens>, Option<SessionTokens>) {
    match store.read() {
        Some(stored) => (
            Some(stored.session.tokens().clone()),
            stored.replaced_tokens,
        ),
        None => (None, None),
    }
}

#[test]
fn golden_files_read_and_write_back_byte_for_byte() {
    for (name, golden) in GOLDEN_FILES {
        let dir = scratch_dir(&format!("golden-{name}"));
        let store = SessionStore::at(&*dir);
        let copied = fs::write(dir.join(SESSION_FILE), golden.trim_end());
        assert!(copied.is_ok(), "{copied:?}");

        let Some(session) = store.read() else {
            panic!("{name} does not parse");
        };
        let written = store.write(&session);

        assert!(written.is_ok(), "{written:?}");
        assert_eq!(
            fs::read_to_string(dir.join(SESSION_FILE)).ok().as_deref(),
            Some(golden.trim_end()),
            "{name}"
        );
    }
}

#[test]
fn golden_files_hold_what_they_say() {
    let Ok(matrix) = serde_json::from_str::<StoredSession>(GOLDEN_FILES[2].1) else {
        panic!("the Matrix golden file does not parse");
    };
    let Ok(oauth) = serde_json::from_str::<StoredSession>(GOLDEN_FILES[3].1) else {
        panic!("the OAuth golden file does not parse");
    };

    assert_eq!(matrix.homeserver_url, "https://matrix.example.org/");
    assert!(matches!(matrix.session, StoredAuthSession::Matrix(_)));
    assert_eq!(
        matrix.session.meta().user_id,
        owned_user_id!("@alice:example.org")
    );
    assert_eq!(matrix.session.tokens(), &tokens("syt_new", "syr_new"));
    assert_eq!(matrix.replaced_tokens, Some(tokens("syt_old", "syr_old")));
    match oauth.session {
        StoredAuthSession::OAuth {
            client_id,
            user_session,
        } => {
            assert_eq!(client_id, "01GOLDENCLIENT");
            assert_eq!(user_session.tokens, tokens("mat_access", "mar_refresh"));
        }
        other => panic!("not an OAuth session: {other:?}"),
    }
}

#[test]
fn tokens_stay_out_of_debug_output() {
    let shown = format!("{:?}", stored(tokens("secret-a", "secret-r"), None));
    assert!(
        !shown.contains("secret-a") && !shown.contains("secret-r"),
        "{shown}"
    );
}

#[test]
fn a_save_keeps_the_tokens_it_replaces_until_other_tokens_replace_them() {
    let dir = scratch_dir("replaced-tokens");
    let store = store_at(&dir, &stored(tokens("fresh", "fresh-refresh"), None));
    let stale = session_of("@me:localhost", tokens("stale", "stale-refresh"));

    let first = store.save("http://127.0.0.1:1", stale.clone());
    let after_first = stored_tokens(&store);
    let repeated = store.save("http://127.0.0.1:1", stale);
    let after_repeating = stored_tokens(&store);
    let adopted = store.adopt_other_tokens(&tokens("stale", "stale-refresh"));
    let after_adopting = stored_tokens(&store);

    assert!(first.is_ok() && repeated.is_ok(), "{first:?} {repeated:?}");
    let stale_over_fresh = (
        Some(tokens("stale", "stale-refresh")),
        Some(tokens("fresh", "fresh-refresh")),
    );
    assert_eq!(after_first, stale_over_fresh);
    assert_eq!(after_repeating, stale_over_fresh);
    assert_eq!(adopted, TokenAdoption::Adopted);
    assert_eq!(
        after_adopting,
        (Some(tokens("fresh", "fresh-refresh")), None)
    );
}

#[test]
fn another_accounts_session_inherits_no_tokens() {
    let previous = stored(tokens("mine", "my-refresh"), None);
    let next = session_of("@other:localhost", tokens("theirs", "their-refresh"));

    assert_eq!(replaced_tokens_after_writing(Some(previous), &next), None);
}

#[test]
fn rejected_tokens_fall_back_to_the_ones_they_replaced_once() {
    let dir = scratch_dir("fallback-once");
    let rejected = tokens("rejected", "rejected-refresh");
    let store = store_at(
        &dir,
        &stored(rejected.clone(), Some(tokens("kept", "kept-refresh"))),
    );

    let first = store.adopt_other_tokens(&rejected);
    let after_first = stored_tokens(&store);
    let second = store.adopt_other_tokens(&tokens("kept", "kept-refresh"));

    assert_eq!(first, TokenAdoption::Adopted);
    assert_eq!(after_first, (Some(tokens("kept", "kept-refresh")), None));
    assert_eq!(second, TokenAdoption::NoOtherTokens);
}

#[test]
fn tokens_another_process_stored_are_tried_as_they_are() {
    let dir = scratch_dir("other-process-tokens");
    let replaced = Some(tokens("older", "older-refresh"));
    let store = store_at(
        &dir,
        &stored(tokens("theirs", "their-refresh"), replaced.clone()),
    );

    let adopted = store.adopt_other_tokens(&tokens("mine", "my-refresh"));

    assert_eq!(adopted, TokenAdoption::Adopted);
    assert_eq!(
        stored_tokens(&store),
        (Some(tokens("theirs", "their-refresh")), replaced)
    );
}

#[test]
fn replaced_tokens_equal_to_the_rejected_ones_are_no_fallback() {
    let dir = scratch_dir("same-fallback");
    let rejected = tokens("rejected", "rejected-refresh");
    let store = store_at(&dir, &stored(rejected.clone(), Some(rejected.clone())));

    assert_eq!(
        store.adopt_other_tokens(&rejected),
        TokenAdoption::NoOtherTokens
    );
}

#[test]
fn a_session_file_that_cannot_be_read_is_a_storage_failure() {
    let dir = scratch_dir("unreadable-session");
    let store = SessionStore::at(&*dir);
    let created = fs::create_dir(dir.join(SESSION_FILE));
    assert!(created.is_ok(), "{created:?}");

    let adopted = store.adopt_other_tokens(&tokens("rejected", "rejected-refresh"));

    assert_eq!(adopted, TokenAdoption::StorageFailed);
}

#[test]
fn a_session_file_that_can_never_be_parsed_has_no_other_tokens() {
    let dir = scratch_dir("unparsable-session");
    let store = SessionStore::at(&*dir);
    let written = fs::write(dir.join(SESSION_FILE), [0xff, 0x00]);
    assert!(written.is_ok(), "{written:?}");

    let adopted = store.adopt_other_tokens(&tokens("rejected", "rejected-refresh"));

    assert_eq!(adopted, TokenAdoption::NoOtherTokens);
}

#[test]
fn only_a_login_makes_the_directory_of_an_account() {
    let dir = scratch_dir("session-no-directory");
    let gone = dir.join("account");
    let store = SessionStore::at(&gone);

    let locked = store.lock().map(|_| ());
    let flight = store.flight_lock_file().map(|_| ());

    assert_eq!(
        locked.err().map(|e| e.kind()),
        Some(io::ErrorKind::NotFound)
    );
    assert_eq!(
        flight.err().map(|e| e.kind()),
        Some(io::ErrorKind::NotFound)
    );
    assert!(!gone.exists());
}

#[test]
fn a_missing_session_is_nothing_stored() {
    let dir = scratch_dir("missing-session");

    assert!(matches!(SessionStore::at(&*dir).load(), Ok(None)));
}

#[test]
fn the_session_file_lock_excludes_other_holders_until_it_is_dropped() {
    let dir = scratch_dir("session-lock");
    let store = SessionStore::at(&*dir);
    let held = store.lock();
    assert!(held.is_ok(), "{held:?}");

    let contender = match fs::File::open(dir.join(SESSION_LOCK_FILE)) {
        Ok(file) => file,
        Err(error) => panic!("opening the lock file failed: {error}"),
    };
    assert!(matches!(
        contender.try_lock(),
        Err(TryLockError::WouldBlock)
    ));
    drop(held);
    assert!(contender.try_lock().is_ok());
}

#[test]
fn each_account_has_a_session_lock_of_its_own() {
    let first = scratch_dir("first-account");
    let second = scratch_dir("second-account");

    let held = SessionStore::at(&*first).lock();
    let other = SessionStore::at(&*second).lock();

    assert!(held.is_ok() && other.is_ok(), "{held:?} {other:?}");
}

#[test]
fn rejected_tokens_adopt_nothing_from_another_accounts_directory() {
    let first = scratch_dir("rejected-account");
    let second = scratch_dir("untouched-account");
    let rejected = tokens("rejected", "rejected-refresh");
    let store = store_at(&first, &stored(rejected.clone(), None));
    let other = store_at(
        &second,
        &stored(
            tokens("theirs", "their-refresh"),
            Some(tokens("old", "old-refresh")),
        ),
    );

    assert_eq!(
        store.adopt_other_tokens(&rejected),
        TokenAdoption::NoOtherTokens
    );
    assert_eq!(
        stored_tokens(&other),
        (
            Some(tokens("theirs", "their-refresh")),
            Some(tokens("old", "old-refresh"))
        )
    );
}

#[test]
fn concurrent_writers_do_not_share_a_temporary_file() {
    const WRITERS: usize = 8;
    let dir = scratch_dir("concurrent-writers");
    let barrier = Arc::new(Barrier::new(WRITERS));
    let threads = (0..WRITERS)
        .map(|writer| {
            let dir = dir.to_path_buf();
            let barrier = barrier.clone();
            std::thread::spawn(move || {
                let store = SessionStore::at(dir);
                barrier.wait();
                store.write(&stored(
                    tokens(&format!("access-{writer}"), "refresh"),
                    None,
                ))
            })
        })
        .collect::<Vec<_>>();

    for thread in threads {
        match thread.join() {
            Ok(written) => assert!(written.is_ok(), "{written:?}"),
            Err(_) => panic!("a writer panicked"),
        }
    }
    let left: HashSet<_> = match fs::read_dir(&*dir) {
        Ok(entries) => entries.flatten().map(|entry| entry.file_name()).collect(),
        Err(error) => panic!("listing failed: {error}"),
    };
    assert_eq!(left, HashSet::from([SESSION_FILE.into()]));
}

#[test]
fn concurrent_fallbacks_consume_the_replaced_tokens_once() {
    const PROCESSES: usize = 8;
    let dir = scratch_dir("concurrent-fallbacks");
    let rejected = tokens("rejected", "rejected-refresh");
    store_at(
        &dir,
        &stored(rejected.clone(), Some(tokens("kept", "kept-refresh"))),
    );
    let barrier = Arc::new(Barrier::new(PROCESSES));

    let threads = (0..PROCESSES)
        .map(|_| {
            let dir = dir.to_path_buf();
            let barrier = barrier.clone();
            let rejected = rejected.clone();
            std::thread::spawn(move || {
                barrier.wait();
                SessionStore::at(dir).adopt_other_tokens(&rejected)
            })
        })
        .collect::<Vec<_>>();

    for thread in threads {
        match thread.join() {
            Ok(adoption) => assert_eq!(adoption, TokenAdoption::Adopted),
            Err(_) => panic!("a process panicked"),
        }
    }
    assert_eq!(
        stored_tokens(&SessionStore::at(&*dir)),
        (Some(tokens("kept", "kept-refresh")), None)
    );
}

/// The disk, with a log of what reached it and a step that fails.
#[derive(Default)]
struct LoggedFiles {
    steps: RefCell<Vec<&'static str>>,
    failing: Option<&'static str>,
}

impl LoggedFiles {
    fn step(&self, step: &'static str) -> io::Result<()> {
        self.steps.borrow_mut().push(step);
        if self.failing == Some(step) {
            return Err(io::Error::other("the disk is full"));
        }
        Ok(())
    }
}

impl SessionFiles for LoggedFiles {
    fn write_new(&self, path: &Path, contents: &[u8]) -> io::Result<File> {
        let file = DiskFiles.write_new(path, contents)?;
        self.step("write")?;
        Ok(file)
    }

    fn sync_file(&self, file: &File) -> io::Result<()> {
        self.step("sync file")?;
        DiskFiles.sync_file(file)
    }

    fn rename(&self, from: &Path, to: &Path) -> io::Result<()> {
        self.step("rename")?;
        DiskFiles.rename(from, to)
    }

    fn sync_dir(&self, dir: &Path) -> io::Result<()> {
        self.step("sync directory")?;
        DiskFiles.sync_dir(dir)
    }
}

fn replaced_with_log(name: &str, files: &LoggedFiles) -> (io::Result<()>, Vec<String>, String) {
    let dir = scratch_dir(name);
    let path = dir.join(SESSION_FILE);
    let written = fs::write(&path, "old");
    assert!(written.is_ok(), "{written:?}");

    let replaced = replace_durably(files, &dir, &dir.join("temporary"), &path, b"new");

    let left: Vec<String> = fs::read_dir(&dir)
        .into_iter()
        .flatten()
        .flatten()
        .map(|entry| entry.file_name().to_string_lossy().into_owned())
        .collect();
    (
        replaced,
        left,
        fs::read_to_string(&path).unwrap_or_default(),
    )
}

/// A rename can reach the disk before the contents it renames, and a session
/// reported as stored has to be there after a power cut.
#[test]
fn a_session_reaches_the_disk_before_it_counts_as_stored() {
    let files = LoggedFiles::default();

    let (replaced, left, contents) = replaced_with_log("durable-order", &files);

    assert!(replaced.is_ok(), "{replaced:?}");
    assert_eq!(
        *files.steps.borrow(),
        ["write", "sync file", "rename", "sync directory"]
    );
    assert_eq!(left, [SESSION_FILE]);
    assert_eq!(contents, "new");
}

#[test]
fn a_session_that_could_not_reach_the_disk_does_not_count_as_stored() {
    for (failing, expected_contents) in [
        ("write", "old"),
        ("sync file", "old"),
        ("rename", "old"),
        ("sync directory", "new"),
    ] {
        let files = LoggedFiles {
            failing: Some(failing),
            ..LoggedFiles::default()
        };

        let name = format!("durable-failing-{}", failing.replace(' ', "-"));
        let (replaced, left, contents) = replaced_with_log(&name, &files);

        assert!(replaced.is_err(), "{failing}");
        assert_eq!(files.steps.borrow().last(), Some(&failing));
        assert_eq!(left, [SESSION_FILE], "{failing}");
        assert_eq!(contents, expected_contents, "{failing}");
    }
}

#[cfg(unix)]
fn mode_of(path: &Path) -> u32 {
    use std::os::unix::fs::PermissionsExt;
    match fs::metadata(path) {
        Ok(metadata) => metadata.permissions().mode() & 0o777,
        Err(error) => panic!("reading the mode of {path:?} failed: {error}"),
    }
}

#[cfg(unix)]
#[test]
fn only_the_user_can_read_the_session_also_after_a_refresh() {
    crate::testing::let_others_read_new_files();
    let dir = scratch_dir("private-session");
    let spent = tokens("access", "refresh");
    let store = store_at(&dir, &stored(spent.clone(), None));
    let session_file = dir.join(SESSION_FILE);
    assert_eq!(mode_of(&session_file), 0o600);

    let meta = session_of("@me:localhost", spent.clone()).meta().clone();
    let flight = match store.begin_refresh(&meta, &spent) {
        Ok(super::FlightStart::Started(flight)) => flight,
        other => panic!("the refresh did not start: {other:?}"),
    };
    assert_eq!(mode_of(&session_file), 0o600);
    let finished = store.finish_refresh(&flight, tokens("access-2", "refresh-2"));
    assert!(
        matches!(finished, Ok(super::FlightEnd::Stored)),
        "{finished:?}"
    );
    assert_eq!(mode_of(&session_file), 0o600);
}

#[cfg(unix)]
#[test]
fn a_temporary_file_left_by_a_dead_process_of_the_same_id_is_replaced() {
    crate::testing::let_others_read_new_files();
    let dir = scratch_dir("left-temporary");
    let temporary = dir.join("session.tmp");
    let target = dir.join("elsewhere");
    if let Err(error) = std::os::unix::fs::symlink(&target, &temporary) {
        panic!("planting the link failed: {error}");
    }

    let written = DiskFiles.write_new(&temporary, b"tokens");
    assert!(written.is_ok(), "{written:?}");
    assert!(!target.exists(), "the write followed a planted link");
    assert_eq!(fs::read(&temporary).ok().as_deref(), Some(&b"tokens"[..]));
    assert_eq!(mode_of(&temporary), 0o600);
}

#[test]
fn readers_of_the_session_never_find_it_missing_while_it_is_saved() {
    let dir = scratch_dir("session-readers");
    let store = SessionStore::at(&*dir);
    // Under the lock, as every write but those of tests is.
    let saved = store.save(
        "http://127.0.0.1:1",
        session_of("@me:localhost", tokens("a0", "r0")),
    );
    assert!(saved.is_ok(), "{saved:?}");
    let saved_all = std::sync::atomic::AtomicBool::new(false);

    std::thread::scope(|scope| {
        let readers: Vec<_> = (0..2)
            .map(|_| {
                scope.spawn(|| {
                    while !saved_all.load(std::sync::atomic::Ordering::SeqCst) {
                        assert!(store.exists());
                        let parsed = store.parse();
                        assert!(matches!(parsed, Ok(Ok(_))), "{parsed:?}");
                    }
                })
            })
            .collect();
        for round in 1..=200 {
            let session = session_of(
                "@me:localhost",
                tokens(&format!("a{round}"), &format!("r{round}")),
            );
            let saved = store.save("http://127.0.0.1:1", session);
            assert!(saved.is_ok(), "{saved:?}");
        }
        saved_all.store(true, std::sync::atomic::Ordering::SeqCst);
        for reader in readers {
            assert!(reader.join().is_ok());
        }
    });

    assert_eq!(stored_tokens(&store).0, Some(tokens("a200", "r200")));
}
