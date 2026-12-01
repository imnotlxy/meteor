//! Where the notifications of ringing calls are written down while they are
//! up. They never expire by themselves, and an app that ends without taking
//! them back, by a crash or a hot restart of its interface, leaves them up
//! for good. So the next run reads what an earlier one left.

use std::{
    fs, io,
    path::PathBuf,
    sync::{
        Mutex, PoisonError,
        atomic::{AtomicBool, AtomicU64, Ordering},
    },
};

/// A file with a list of entries, in the app's data directory.
#[derive(Clone, Debug)]
pub struct Record {
    path: PathBuf,
    /// Every list written, for a test to see.
    #[cfg(test)]
    written: std::sync::Arc<Mutex<Vec<Vec<String>>>>,
}

impl Record {
    pub fn at(path: impl Into<PathBuf>) -> Self {
        Self {
            path: path.into(),
            #[cfg(test)]
            written: std::sync::Arc::default(),
        }
    }

    /// What was last written, or nothing when it cannot be read.
    fn read(&self) -> Vec<String> {
        fs::read(&self.path)
            .ok()
            .and_then(|bytes| serde_json::from_slice(&bytes).ok())
            .unwrap_or_default()
    }

    /// Failing to write is not worth more than the notification that may
    /// then stay up: those this run shows it still takes back itself. The
    /// file is replaced in one step, so that a crash or a reader meanwhile
    /// never finds half of it, which would read as nothing left up.
    fn write(&self, entries: &[String]) {
        #[cfg(test)]
        self.written
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .push(entries.to_vec());
        let written = if entries.is_empty() {
            match fs::remove_file(&self.path) {
                Err(error) if error.kind() != io::ErrorKind::NotFound => Err(error),
                _ => Ok(()),
            }
        } else {
            self.path
                .parent()
                .map_or(Ok(()), fs::create_dir_all)
                .and_then(|()| serde_json::to_vec(entries).map_err(io::Error::other))
                .and_then(|json| self.replace_with(&json))
        };
        if let Err(error) = written {
            eprintln!("meteor: the notifications up were not written down: {error}");
        }
    }
}

impl Record {
    fn replace_with(&self, json: &[u8]) -> io::Result<()> {
        static WRITES: AtomicU64 = AtomicU64::new(0);
        let write = WRITES.fetch_add(1, Ordering::Relaxed);
        let mut temp = self.path.clone().into_os_string();
        temp.push(format!(".{}.{write}.tmp", std::process::id()));
        let temp = PathBuf::from(temp);
        fs::write(&temp, json)?;
        fs::rename(&temp, &self.path).inspect_err(|_| {
            let _ = fs::remove_file(&temp);
        })
    }
}

/// A run's view of a [`Record`]: hands out what an earlier run left once, and
/// writes what this one shows only after reading that, so that nothing left
/// is overwritten before it is taken back.
pub(crate) struct Leftovers {
    record: Option<Record>,
    earlier: tokio::sync::OnceCell<Vec<String>>,
    taken: AtomicBool,
    /// What this run wrote last; unknown until it writes.
    saved: Mutex<Option<Vec<String>>>,
    /// Writes go out one after another, in the order they were asked for.
    writing: tokio::sync::Mutex<()>,
}

impl Leftovers {
    pub(crate) fn new(record: Option<Record>) -> Self {
        Self {
            record,
            earlier: tokio::sync::OnceCell::new(),
            taken: AtomicBool::new(false),
            saved: Mutex::new(None),
            writing: tokio::sync::Mutex::new(()),
        }
    }

    async fn earlier(&self) -> &Vec<String> {
        self.earlier
            .get_or_init(|| async {
                match self.record.clone() {
                    Some(record) => tokio::task::spawn_blocking(move || record.read())
                        .await
                        .unwrap_or_default(),
                    None => Vec::new(),
                }
            })
            .await
    }

    /// What an earlier run left, for the first caller only.
    pub(crate) async fn take(&self) -> Vec<String> {
        let earlier = self.earlier().await;
        if self.taken.swap(true, Ordering::SeqCst) {
            return Vec::new();
        }
        earlier.clone()
    }

    /// Takes `entries` as what is up now, to be written by [`Self::flush`].
    /// Whether that differs from what was taken last.
    pub(crate) fn note(&self, entries: Vec<String>) -> bool {
        if self.record.is_none() {
            return false;
        }
        let mut saved = self.saved.lock().unwrap_or_else(PoisonError::into_inner);
        if saved.as_ref() == Some(&entries) {
            return false;
        }
        *saved = Some(entries);
        true
    }

    /// Writes down what was noted last, whichever of several of these gets
    /// to it last.
    pub(crate) async fn flush(&self) {
        let Some(record) = self.record.clone() else {
            return;
        };
        self.earlier().await;
        let _turn = self.writing.lock().await;
        let latest = self
            .saved
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone();
        if let Some(entries) = latest {
            let _ = tokio::task::spawn_blocking(move || record.write(&entries)).await;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::{Leftovers, Record};
    use meteor_net::testing::scratch_dir;
    use std::{fs, sync::PoisonError};

    mod a_record {
        use super::*;

        #[test]
        fn reads_back_what_it_wrote_and_nothing_before() {
            let dir = scratch_dir("record-reads-back");
            let record = Record::at(dir.join("meteor/calls.json"));
            assert!(record.read().is_empty());

            record.write(&["a 1".to_owned(), "b 2".to_owned()]);

            assert_eq!(record.read(), ["a 1", "b 2"]);
        }

        #[test]
        fn leaves_no_file_when_nothing_is_up() {
            let dir = scratch_dir("record-no-file");
            let path = dir.join("meteor/calls.json");
            let record = Record::at(&path);

            record.write(&["a 1".to_owned()]);
            record.write(&[]);

            assert!(!path.exists());
            assert!(record.read().is_empty());
        }

        #[test]
        fn reads_nothing_from_a_file_it_cannot_make_sense_of() {
            let dir = scratch_dir("record-garbled");
            let path = dir.join("calls.json");
            if let Err(error) = fs::write(&path, "{not json") {
                panic!("not written: {error}");
            }

            assert!(Record::at(&path).read().is_empty());
        }
    }

    mod a_run {
        use super::*;

        fn left(name: &str, entries: &[&str]) -> (meteor_net::testing::ScratchDir, Record) {
            let dir = scratch_dir(name);
            let record = Record::at(dir.join("calls.json"));
            let entries: Vec<String> = entries.iter().map(|&entry| entry.to_owned()).collect();
            record.write(&entries);
            (dir, record)
        }

        #[tokio::test]
        async fn takes_what_an_earlier_run_left_even_after_it_wrote_its_own_and_only_once() {
            let (_dir, record) = left("record-leftovers", &["left"]);
            let leftovers = Leftovers::new(Some(record.clone()));

            assert!(leftovers.note(vec!["mine".to_owned()]));
            leftovers.flush().await;

            assert_eq!(leftovers.take().await, ["left"]);
            assert!(leftovers.take().await.is_empty());
            assert_eq!(record.read(), ["mine"]);
        }

        #[tokio::test]
        async fn writes_only_what_differs_from_what_it_wrote_last() {
            let (_dir, record) = left("record-differs", &["left"]);
            let leftovers = Leftovers::new(Some(record.clone()));
            let before = record
                .written
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .len();

            // Each written as the notifications do, once it differs.
            let mut writes = Vec::new();
            for entries in [Vec::new(), Vec::new(), vec!["mine".to_owned()]] {
                let differs = leftovers.note(entries);
                if differs {
                    leftovers.flush().await;
                }
                writes.push(differs);
            }

            assert_eq!(writes, [true, false, true]);
            assert_eq!(record.read(), ["mine"]);
            let written = record
                .written
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .split_off(before);
            assert_eq!(written, [Vec::<String>::new(), vec!["mine".to_owned()]]);
        }
    }
}
