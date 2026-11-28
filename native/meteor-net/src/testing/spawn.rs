//! Starting another process from a test that runs beside others in one
//! process. Starting it copies the files the process has open into the new
//! process until it gets to `exec`, which with a large test binary takes
//! long enough to matter: a lock file another test lets go of meanwhile
//! stays locked by the copy, and that test finds it held. So the new process
//! is started from a thread that has none of them open.

#[cfg(unix)]
use std::os::fd::OwnedFd as OwnedStream;
#[cfg(windows)]
use std::os::windows::io::OwnedHandle as OwnedStream;
use std::{
    io,
    process::{Child, Command, Stdio},
};

/// Where a standard stream of the process goes.
#[derive(Debug, Default)]
pub enum Stream {
    /// Where this process's goes.
    #[default]
    Inherit,
    Null,
    /// A pipe to the test, as with [`Stdio::piped`].
    Piped,
    /// A file, a pipe or a socket the test has open, which is the process's
    /// from then on.
    Fd(OwnedStream),
}

impl<T: Into<OwnedStream>> From<T> for Stream {
    fn from(fd: T) -> Self {
        Self::Fd(fd.into())
    }
}

/// The standard streams of the process. They are all [`spawn`] sees of
/// them: whatever the command itself was told about them is let go of.
#[derive(Debug, Default)]
pub struct Streams {
    pub stdin: Stream,
    pub stdout: Stream,
    pub stderr: Stream,
}

impl Streams {
    /// Pipes to the test for stdin and stdout.
    pub fn piped_in_and_out() -> Self {
        Self {
            stdin: Stream::Piped,
            stdout: Stream::Piped,
            stderr: Stream::Inherit,
        }
    }

    /// A pipe to the test for stdout.
    pub fn piped_out() -> Self {
        Self {
            stdout: Stream::Piped,
            ..Self::default()
        }
    }

    /// Stdout goes nowhere.
    pub fn quiet() -> Self {
        Self {
            stdout: Stream::Null,
            ..Self::default()
        }
    }
}

/// Lets go of what `command` holds of its standard streams, here, in the
/// table of descriptors they were opened in.
fn forget_streams(command: &mut Command) {
    command
        .stdin(Stdio::inherit())
        .stdout(Stdio::inherit())
        .stderr(Stdio::inherit());
}

/// [`Command::spawn`] without passing on any file this process has open
/// beyond the standard streams, even for the moment until `exec`.
#[cfg(target_os = "linux")]
pub fn spawn(mut command: Command, streams: Streams) -> io::Result<Child> {
    use std::{
        os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd},
        process::{ChildStderr, ChildStdin, ChildStdout},
        thread,
    };

    /// What the new process gets of a stream, and what the test keeps.
    enum Prepared {
        Inherit,
        Null,
        Fd {
            child: OwnedFd,
            test: Option<OwnedFd>,
        },
    }

    fn prepare(stream: Stream, child_reads: bool) -> io::Result<Prepared> {
        Ok(match stream {
            Stream::Inherit => Prepared::Inherit,
            Stream::Null => Prepared::Null,
            Stream::Fd(fd) => Prepared::Fd {
                child: fd,
                test: None,
            },
            Stream::Piped => {
                let (reader, writer) = io::pipe()?;
                let (child, test) = if child_reads {
                    (OwnedFd::from(reader), OwnedFd::from(writer))
                } else {
                    (OwnedFd::from(writer), OwnedFd::from(reader))
                };
                Prepared::Fd {
                    child,
                    test: Some(test),
                }
            }
        })
    }

    /// What the new process gets, as the thread with a table of its own
    /// takes it: a descriptor of the shared table by number, as only that
    /// number means the same in the other table.
    #[derive(Clone, Copy)]
    enum Handed {
        Inherit,
        Null,
        Shared(RawFd),
    }

    fn handed(prepared: &Prepared) -> Handed {
        match prepared {
            Prepared::Inherit => Handed::Inherit,
            Prepared::Null => Handed::Null,
            Prepared::Fd { child, .. } => Handed::Shared(child.as_raw_fd()),
        }
    }

    forget_streams(&mut command);
    let prepared = [
        prepare(streams.stdin, true)?,
        prepare(streams.stdout, false)?,
        prepare(streams.stderr, false)?,
    ];
    let handed = prepared.each_ref().map(handed);
    let spawned = thread::scope(|scope| {
        scope
            .spawn(move || -> io::Result<Child> {
                let mut command = command;
                unshare_without_descriptors()?;
                let process = ProcessFd::open()?;
                let to_stdio = |handed| -> io::Result<Stdio> {
                    Ok(match handed {
                        Handed::Inherit => Stdio::inherit(),
                        Handed::Null => Stdio::null(),
                        Handed::Shared(fd) => Stdio::from(process.copy_of(fd)?),
                    })
                };
                let [stdin, stdout, stderr] = handed;
                command
                    .stdin(to_stdio(stdin)?)
                    .stdout(to_stdio(stdout)?)
                    .stderr(to_stdio(stderr)?);
                drop(process);
                // `command` now holds descriptors of this thread's table, so
                // it ends here.
                command.spawn()
            })
            .join()
    });
    let mut child = match spawned {
        Ok(child) => child?,
        Err(panic) => std::panic::resume_unwind(panic),
    };
    let [stdin, stdout, stderr] = prepared.map(|prepared| match prepared {
        Prepared::Fd { test, .. } => test,
        Prepared::Inherit | Prepared::Null => None,
    });
    child.stdin = stdin.map(ChildStdin::from);
    child.stdout = stdout.map(ChildStdout::from);
    child.stderr = stderr.map(ChildStderr::from);
    return Ok(child);

    /// Gives this thread a table of descriptors of its own with only the
    /// standard streams in it. The kernel copies no others into it, so for
    /// no moment does it hold a file another thread lets go of.
    fn unshare_without_descriptors() -> io::Result<()> {
        // SAFETY: the flag closes the descriptors of the new table only, so
        // whatever holds one of them in the table of the other threads keeps
        // it; nothing in this thread holds any.
        let unshared = unsafe {
            libc::syscall(
                libc::SYS_close_range,
                3,
                libc::c_uint::MAX,
                libc::CLOSE_RANGE_UNSHARE,
            )
        };
        if unshared != 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(())
    }

    /// This process, from which a thread with a table of its own takes
    /// copies of descriptors of the table the other threads share.
    struct ProcessFd(OwnedFd);

    impl ProcessFd {
        fn open() -> io::Result<Self> {
            // SAFETY: plain system call on this process's id.
            let fd = unsafe { libc::syscall(libc::SYS_pidfd_open, libc::getpid(), 0) };
            if fd < 0 {
                return Err(io::Error::last_os_error());
            }
            // SAFETY: the kernel just opened `fd` for us.
            Ok(Self(unsafe { OwnedFd::from_raw_fd(fd as RawFd) }))
        }

        /// A new descriptor in this thread's table for the open file `fd`
        /// is in the shared one, as `dup` would make it there; it is closed
        /// on `exec`.
        fn copy_of(&self, fd: RawFd) -> io::Result<OwnedFd> {
            // SAFETY: plain system call; the caller keeps `fd` open in the
            // shared table until this returns.
            let copy = unsafe { libc::syscall(libc::SYS_pidfd_getfd, self.0.as_raw_fd(), fd, 0) };
            if copy < 0 {
                return Err(io::Error::last_os_error());
            }
            // SAFETY: the kernel just opened `copy` for us.
            Ok(unsafe { OwnedFd::from_raw_fd(copy as RawFd) })
        }
    }
}

#[cfg(not(target_os = "linux"))]
pub fn spawn(mut command: Command, streams: Streams) -> io::Result<Child> {
    fn stdio(stream: Stream) -> Stdio {
        match stream {
            Stream::Inherit => Stdio::inherit(),
            Stream::Null => Stdio::null(),
            Stream::Piped => Stdio::piped(),
            Stream::Fd(fd) => Stdio::from(fd),
        }
    }
    forget_streams(&mut command);
    command
        .stdin(stdio(streams.stdin))
        .stdout(stdio(streams.stdout))
        .stderr(stdio(streams.stderr))
        .spawn()
}

// The processes these start are `sh` scripts.
#[cfg(all(test, unix))]
mod tests {
    use super::{Stream, Streams, spawn};
    use crate::testing::scratch_dir;
    use std::{
        fs::{self, File},
        io::{Read, Write},
        os::fd::{AsRawFd, OwnedFd},
        process::{Command, Stdio},
    };

    fn sh(script: &str) -> Command {
        let mut command = Command::new("sh");
        command.args(["-c", script]);
        command
    }

    #[test]
    fn stdout_and_stderr_can_go_to_files_the_test_opened() -> Result<(), Box<dyn std::error::Error>>
    {
        let dir = scratch_dir("spawn-into-files");
        let out = dir.join("out");
        let err = dir.join("err");
        let streams = Streams {
            stdout: File::create(&out)?.into(),
            stderr: Stream::Fd(OwnedFd::from(File::create(&err)?)),
            ..Streams::default()
        };

        let status = spawn(sh("echo out; echo err >&2"), streams)?.wait()?;

        assert!(status.success());
        assert_eq!(fs::read_to_string(out)?, "out\n");
        assert_eq!(fs::read_to_string(err)?, "err\n");
        Ok(())
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn a_null_stream_goes_nowhere() -> Result<(), Box<dyn std::error::Error>> {
        let dir = scratch_dir("spawn-null");
        let err = dir.join("err");
        let streams = Streams {
            stdout: Stream::Null,
            stderr: File::create(&err)?.into(),
            ..Streams::default()
        };

        let status = spawn(sh("exec 3>&1; readlink /proc/self/fd/3 >&2"), streams)?.wait()?;

        assert!(status.success());
        assert_eq!(fs::read_to_string(err)?, "/dev/null\n");
        Ok(())
    }

    #[test]
    fn a_file_written_to_before_is_written_on_where_it_was()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = scratch_dir("spawn-shared-offset");
        let path = dir.join("log");
        let mut log = File::create(&path)?;
        log.write_all(b"before\n")?;

        let streams = Streams {
            stdout: log.into(),
            ..Streams::default()
        };
        let status = spawn(sh("echo after"), streams)?.wait()?;

        assert!(status.success());
        assert_eq!(fs::read_to_string(path)?, "before\nafter\n");
        Ok(())
    }

    #[test]
    fn what_the_command_held_of_its_streams_is_let_go_of_where_it_was_opened()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = scratch_dir("spawn-command-streams");
        let path = dir.join("told-to-command");
        let mut command = sh("echo piped");
        command
            .stderr(File::create(&path)?)
            .stdout(Stdio::from(File::create(&path)?));

        let mut child = spawn(command, Streams::piped_out())?;
        let mut piped = String::new();
        if let Some(stdout) = child.stdout.as_mut() {
            stdout.read_to_string(&mut piped)?;
        }

        assert!(child.wait()?.success());
        assert_eq!(piped, "piped\n");
        assert_eq!(fs::read_to_string(path)?, "");
        Ok(())
    }

    #[test]
    fn stdin_and_stdout_can_be_pipes_to_the_test() -> Result<(), Box<dyn std::error::Error>> {
        let mut child = spawn(
            sh("read line; echo \"got $line\""),
            Streams::piped_in_and_out(),
        )?;
        if let Some(mut stdin) = child.stdin.take() {
            stdin.write_all(b"this\n")?;
        }
        let mut answer = String::new();
        if let Some(stdout) = child.stdout.as_mut() {
            stdout.read_to_string(&mut answer)?;
        }

        assert!(child.wait()?.success());
        assert_eq!(answer, "got this\n");
        Ok(())
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn the_process_has_no_other_file_of_the_test_open() -> Result<(), Box<dyn std::error::Error>> {
        let dir = scratch_dir("spawn-no-other-files");
        let held = File::create(dir.join("held"))?;
        // Even one `exec` would pass on.
        // SAFETY: plain system call on a descriptor `held` keeps open.
        let inheritable = unsafe { libc::fcntl(held.as_raw_fd(), libc::F_SETFD, 0) };
        assert_eq!(inheritable, 0);
        let mut child = spawn(sh("ls /proc/self/fd"), Streams::piped_out())?;
        let mut open = String::new();
        if let Some(stdout) = child.stdout.as_mut() {
            stdout.read_to_string(&mut open)?;
        }
        drop(held);

        assert!(child.wait()?.success());
        let mut descriptors: Vec<u32> = open.lines().filter_map(|line| line.parse().ok()).collect();
        descriptors.sort_unstable();
        // `ls` opens one more to list the others.
        assert_eq!(descriptors[..3], [0, 1, 2], "{descriptors:?}");
        assert!(descriptors.len() <= 4, "{descriptors:?}");
        Ok(())
    }
}
