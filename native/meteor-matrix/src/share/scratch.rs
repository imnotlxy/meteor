//! Where one share keeps what it stages on the way to the server: nothing of
//! it is the account's, whose store and media only the app writes.
//!
//! Each share has a directory of its own with a lock it holds for as long as
//! it runs, so a later share can tell the leavings of a process that was
//! killed, which is how the system ends an extension that takes too long.

use meteor_net::AccountTasks;
use meteor_store::{Store, StoreError};
use std::{
    fs::{self, File, TryLockError},
    io,
    path::{Path, PathBuf},
    sync::{
        Arc,
        atomic::{AtomicU32, Ordering},
    },
};

const SCRATCH_DIR: &str = "share_scratch";
const SWEEP_LOCK: &str = "sweep.lock";
const OWNER_LOCK: &str = "owner.lock";
const DATABASE: &str = "share.sqlite3";

static NEXT: AtomicU32 = AtomicU32::new(0);

pub(super) struct Scratch {
    dir: PathBuf,
    _owner: File,
    pub(super) store: Arc<Store>,
    pub(super) tasks: AccountTasks,
}

fn lock_file(path: &Path) -> io::Result<File> {
    File::options()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .open(path)
}

/// Removes what dead owners left. Under the sweep lock, so that a directory
/// being made is not taken for one left behind.
fn remove_left_behind(root: &Path) -> io::Result<()> {
    for entry in fs::read_dir(root)? {
        let path = entry?.path();
        if !path.is_dir() {
            continue;
        }
        let abandoned = match File::open(path.join(OWNER_LOCK)) {
            Ok(owner) => match owner.try_lock() {
                Ok(()) => true,
                Err(TryLockError::WouldBlock) => false,
                Err(TryLockError::Error(error)) => return Err(error),
            },
            Err(error) if error.kind() == io::ErrorKind::NotFound => true,
            Err(error) => return Err(error),
        };
        if abandoned {
            fs::remove_dir_all(&path)?;
        }
    }
    Ok(())
}

fn claim(app_dir: &Path) -> io::Result<(PathBuf, File)> {
    let root = app_dir.join(SCRATCH_DIR);
    fs::create_dir_all(&root)?;
    let sweep = lock_file(&root.join(SWEEP_LOCK))?;
    sweep.lock()?;
    remove_left_behind(&root)?;
    let name = format!(
        "{}-{}",
        std::process::id(),
        NEXT.fetch_add(1, Ordering::Relaxed)
    );
    let dir = root.join(name);
    fs::create_dir_all(&dir)?;
    let owner = lock_file(&dir.join(OWNER_LOCK))?;
    owner.lock()?;
    Ok((dir, owner))
}

impl Scratch {
    pub(super) async fn open(app_dir: &Path) -> io::Result<Self> {
        let app_dir = app_dir.to_path_buf();
        let claimed = tokio::task::spawn_blocking(move || claim(&app_dir));
        let (dir, owner) = claimed.await.map_err(io::Error::other)??;
        match Store::open(dir.join(DATABASE)).await {
            Ok(store) => Ok(Self {
                dir,
                _owner: owner,
                store: Arc::new(store),
                tasks: AccountTasks::new(),
            }),
            Err(error) => {
                let _ = fs::remove_dir_all(&dir);
                Err(io::Error::other(error))
            }
        }
    }

    pub(super) fn media_root(&self) -> PathBuf {
        self.dir.join("media")
    }

    /// Ends what still runs on it and takes everything staged away.
    pub(super) async fn remove(self) {
        self.tasks.end().await;
        let closed: Result<(), StoreError> = self.store.close().await;
        if let Err(error) = closed {
            eprintln!("meteor: closing the store of a share failed: {error}");
        }
        let dir = self.dir.clone();
        let removed = tokio::task::spawn_blocking(move || fs::remove_dir_all(dir)).await;
        if !matches!(removed, Ok(Ok(()))) {
            eprintln!("meteor: removing what a share staged failed: {removed:?}");
        }
    }
}
