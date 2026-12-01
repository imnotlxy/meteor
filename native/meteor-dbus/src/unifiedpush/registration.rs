//! The registration kept in `unifiedpush.json` of the app's data directory:
//! which distributor, the token it knows the app by, and the endpoint it
//! gave. Whoever holds the app's name on the bus checks the token of each
//! call against it and keeps what the distributor says: the app while it
//! runs, and the helper while it does not, for the app to act on when it
//! next starts. Nothing else reads or writes the file.
//!
//! The two may both be at it while the name changes hands, so every change
//! is made with [`Registration::update`]: under a lock of the file that both
//! take, to what the file holds at that moment, and for a distributor's call
//! only while the file still holds the token it came with. Nothing waits for
//! the bus or the network with the lock held.

use serde::{Deserialize, Serialize};
use std::{
    fs, io,
    path::Path,
    sync::atomic::{AtomicU64, Ordering},
};

pub const FILE: &str = "unifiedpush.json";
/// Locked while the file is changed.
const LOCK: &str = "unifiedpush.json.lock";

#[derive(Clone, Debug, Default, Deserialize, Serialize, PartialEq, Eq)]
pub struct Registration {
    pub distributor: Option<String>,
    pub token: Option<String>,
    pub endpoint: Option<String>,
    /// The distributor ended the registration: the app waits for the user to
    /// choose a distributor again rather than registering on its own.
    #[serde(default)]
    pub ended: bool,
}

impl Registration {
    /// Missing or unreadable is no registration: no call has a token then.
    pub fn load(data_dir: &Path) -> Self {
        fs::read(data_dir.join(FILE))
            .ok()
            .and_then(|bytes| serde_json::from_slice(&bytes).ok())
            .unwrap_or_default()
    }

    /// Has the file hold this registration, whatever it holds now.
    pub fn save(&self, data_dir: &Path) -> io::Result<()> {
        Self::update(data_dir, |_| Some(self.clone())).map(|_| ())
    }

    /// Changes the registration as the file holds it now into what `change`
    /// makes of it, unless it makes nothing of it, and gives what the file
    /// holds then. Under the lock both the app and the helper take, so
    /// that neither change is lost to the other.
    pub fn update(
        data_dir: &Path,
        change: impl FnOnce(Self) -> Option<Self>,
    ) -> io::Result<Option<Self>> {
        fs::create_dir_all(data_dir)?;
        let lock = fs::File::options()
            .create(true)
            .truncate(false)
            .write(true)
            .open(data_dir.join(LOCK))?;
        lock.lock()?;
        let Some(changed) = change(Self::load(data_dir)) else {
            return Ok(None);
        };
        changed.write(data_dir)?;
        Ok(Some(changed))
    }

    /// Replaces the file in one step, so that the app and the helper never
    /// read half of what the other wrote.
    fn write(&self, data_dir: &Path) -> io::Result<()> {
        static WRITES: AtomicU64 = AtomicU64::new(0);
        let json = serde_json::to_vec(self).map_err(io::Error::other)?;
        let write = WRITES.fetch_add(1, Ordering::Relaxed);
        let temp = data_dir.join(format!("{FILE}.{}.{write}.tmp", std::process::id()));
        fs::write(&temp, json)?;
        fs::rename(&temp, data_dir.join(FILE)).inspect_err(|_| {
            let _ = fs::remove_file(&temp);
        })
    }

    pub fn knows(&self, token: &str) -> bool {
        self.token.as_deref() == Some(token)
    }

    /// The distributor moved the registration to `endpoint`.
    pub fn with_endpoint(self, endpoint: String) -> Self {
        Self {
            endpoint: Some(endpoint),
            ..self
        }
    }

    /// The distributor ended the registration.
    pub fn ended(self) -> Self {
        Self {
            distributor: None,
            token: None,
            endpoint: None,
            ended: true,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::{FILE, LOCK, Registration};
    use std::fs;

    fn registered(token: &str) -> Registration {
        Registration {
            distributor: Some("org.unifiedpush.Distributor.test".to_owned()),
            token: Some(token.to_owned()),
            endpoint: Some("https://up.example/up/1".to_owned()),
            ended: false,
        }
    }

    #[test]
    fn changes_the_file_with_the_lock_of_it_held() {
        let dir = meteor_net::testing::scratch_dir("registration-locked");
        assert!(registered("token").save(&dir).is_ok());

        let updated = Registration::update(&dir, |current| {
            let lock = fs::File::open(dir.join(LOCK));
            let held = lock.map(|lock| lock.try_lock());
            assert!(
                matches!(held, Ok(Err(fs::TryLockError::WouldBlock))),
                "{held:?}"
            );
            Some(current.with_endpoint("https://up.example/up/2".to_owned()))
        });

        assert!(matches!(updated, Ok(Some(_))), "{updated:?}");
        assert_eq!(
            Registration::load(&dir).endpoint.as_deref(),
            Some("https://up.example/up/2")
        );
    }

    #[test]
    fn a_change_for_a_token_the_file_no_longer_holds_changes_nothing() {
        let dir = meteor_net::testing::scratch_dir("registration-replaced");
        // What the helper read as it started, before the app registered
        // with another distributor.
        let read_before = registered("old");
        assert!(registered("new").save(&dir).is_ok());

        let updated = Registration::update(&dir, |current| {
            current
                .knows(read_before.token.as_deref().unwrap_or_default())
                .then(|| current.with_endpoint("https://up.example/up/old".to_owned()))
        });

        assert!(matches!(updated, Ok(None)), "{updated:?}");
        assert_eq!(Registration::load(&dir), registered("new"));
        let left: Vec<String> = fs::read_dir(&*dir)
            .into_iter()
            .flatten()
            .flatten()
            .map(|entry| entry.file_name().to_string_lossy().into_owned())
            .collect();
        assert!(
            left.iter().all(|name| name == FILE || name == LOCK),
            "{left:?}"
        );
    }
}
