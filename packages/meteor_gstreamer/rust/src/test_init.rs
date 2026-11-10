//! GStreamer for the tests, which start it one process at a time.
//!
//! GStreamer keeps what its plugins offer in a registry cache, and a process
//! that finds the cache missing or out of date loads every plugin to write
//! it anew. Nextest runs each test in its own process, so without the cache
//! all of them do that at once, and plugins that set up a GPU to see what it
//! can decode wait for each other in its driver: the scans then take as long
//! as all of them together, which is longer than a test may run. Only the
//! first process scans when each waits for the one before, as the others
//! find the cache it wrote.
//!
//! The cache only describes the installed plugins, so tests sharing it
//! share nothing of their own.

use crate::scratch::scratch_dir;
use gstreamer as gst;
use std::fs::File;
use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};

const LOCK_NAME: &str = "meteor-tests.lock";
const REGISTRY_VARIABLES: [&str; 2] = ["GST_REGISTRY_1_0", "GST_REGISTRY"];

/// Where GStreamer was told to keep its cache, if it was.
fn registry_override() -> Option<PathBuf> {
    REGISTRY_VARIABLES
        .iter()
        .find_map(std::env::var_os)
        .map(PathBuf::from)
}

fn registry_directory() -> PathBuf {
    registry_override()
        .and_then(|registry| registry.parent().map(Path::to_owned))
        .unwrap_or_else(|| gst::glib::user_cache_dir().join("gstreamer-1.0"))
}

/// The turn at the registry cache in `directory`, held until dropped, or
/// until the process ends however it does.
fn turn_at(directory: &Path) -> File {
    let path = directory.join(LOCK_NAME);
    let lock = std::fs::create_dir_all(directory)
        .and_then(|()| {
            File::options()
                .create(true)
                .truncate(false)
                .write(true)
                .open(&path)
        })
        .and_then(|lock| lock.lock().map(|()| lock));
    match lock {
        Ok(lock) => lock,
        Err(error) => panic!("no turn at the registry cache through {path:?}: {error}"),
    }
}

/// Runs `first_use` while no other test process starts GStreamer.
fn alone_at_the_registry<T>(first_use: impl FnOnce() -> T) -> T {
    let _turn = turn_at(&registry_directory());
    first_use()
}

fn start() {
    if let Err(error) = gst::init() {
        panic!("GStreamer did not initialize: {error}");
    }
}

pub fn init() {
    alone_at_the_registry(start);
}

const WAITING: &str = "meteor-registry:waiting";
const FOUND: &str = "meteor-registry:found";
const SCANNED: &str = "meteor-registry:scanned";

/// Also what each process of the test below runs, with a cache of its own
/// to share with the others.
#[test]
fn a_process_tells_whether_the_registry_cache_was_there() {
    println!("{WAITING}");
    let found = alone_at_the_registry(|| {
        let found = registry_override().is_some_and(|registry| registry.exists());
        start();
        found
    });
    println!("{}", if found { FOUND } else { SCANNED });
}

struct Starting {
    process: Child,
    lines: std::io::Lines<BufReader<std::process::ChildStdout>>,
}

impl Starting {
    fn new(registry: &Path) -> Self {
        let Ok(tests) = std::env::current_exe() else {
            panic!("the tests do not know their own path");
        };
        let mut command = Command::new(tests);
        command
            .args([
                "--exact",
                "test_init::a_process_tells_whether_the_registry_cache_was_there",
                "--nocapture",
            ])
            .stdout(Stdio::piped());
        for variable in REGISTRY_VARIABLES {
            command.env_remove(variable);
        }
        command.env("GST_REGISTRY", registry);
        let mut process = match command.spawn() {
            Ok(process) => process,
            Err(error) => panic!("the process did not start: {error}"),
        };
        let Some(output) = process.stdout.take() else {
            panic!("the process has no output");
        };
        Self {
            process,
            lines: BufReader::new(output).lines(),
        }
    }

    /// The next of this module's lines among what the test harness prints.
    fn told(&mut self) -> String {
        loop {
            match self.lines.next() {
                Some(Ok(line)) if [WAITING, FOUND, SCANNED].contains(&line.as_str()) => {
                    return line;
                }
                Some(Ok(_)) => {}
                other => panic!("the process ended without telling: {other:?}"),
            }
        }
    }
}

impl Drop for Starting {
    fn drop(&mut self) {
        let _ = self.process.kill();
        let _ = self.process.wait();
    }
}

#[test]
fn processes_starting_together_scan_the_plugins_once() {
    let directory = scratch_dir("gst-registry");
    let registry = directory.join("registry.bin");
    let turn = turn_at(&directory);
    let mut processes = (0..4).map(|_| Starting::new(&registry)).collect::<Vec<_>>();
    for process in &mut processes {
        assert_eq!(process.told(), WAITING);
    }
    drop(turn);

    let mut told = processes.iter_mut().map(Starting::told).collect::<Vec<_>>();
    told.sort();
    assert_eq!(told, [FOUND, FOUND, FOUND, SCANNED]);
}
