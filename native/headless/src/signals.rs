//! The ways out that come from outside and that nothing may hold up.
//!
//! SIGTERM has no signal handler: it stays blocked in every thread, and one
//! thread takes it with `sigwait`. The end of stdin is seen without reading,
//! because a saturated process does not read.

#[cfg(unix)]
fn sigterm_set() -> libc::sigset_t {
    // SAFETY: `sigemptyset` initializes the set `sigaddset` then adds to.
    unsafe {
        let mut set = std::mem::zeroed();
        libc::sigemptyset(&mut set);
        libc::sigaddset(&mut set, libc::SIGTERM);
        set
    }
}

/// Call before any thread starts, for all of them to inherit it.
pub fn block_sigterm() {
    #[cfg(unix)]
    // SAFETY: the set is valid, and the old mask is not asked for.
    unsafe {
        libc::pthread_sigmask(libc::SIG_BLOCK, &sigterm_set(), std::ptr::null_mut());
    }
}

/// Runs `action` on SIGTERM, on a thread of its own.
pub fn on_sigterm(action: impl FnOnce() + Send + 'static) {
    #[cfg(unix)]
    {
        let waiter = std::thread::Builder::new()
            .name("headless-signals".to_owned())
            .spawn(move || {
                let mut signal = 0;
                // SAFETY: both pointers are valid for the call.
                if unsafe { libc::sigwait(&sigterm_set(), &mut signal) } == 0 {
                    action();
                }
            });
        if let Err(error) = waiter {
            eprintln!("meteor-headless: SIGTERM stays blocked: {error}");
        }
    }
    #[cfg(not(unix))]
    drop(action);
}

/// Runs `action` once the writing end of stdin is closed, whether or not lines
/// are left to read. Elsewhere than on Unix, nothing tells that without
/// reading, so a saturated process there only notices when it reads again.
pub fn on_stdin_hang_up(action: impl FnOnce() + Send + 'static) {
    #[cfg(unix)]
    {
        let waiter = std::thread::Builder::new()
            .name("headless-hang-up".to_owned())
            .spawn(move || {
                if stdin_hung_up() {
                    action();
                }
            });
        if let Err(error) = waiter {
            eprintln!("meteor-headless: only reading will show the end of stdin: {error}");
        }
    }
    #[cfg(not(unix))]
    drop(action);
}

/// Waits for POLLHUP, which a poll for no events still reports.
#[cfg(all(unix, not(any(target_vendor = "apple", target_os = "freebsd"))))]
fn stdin_hung_up() -> bool {
    let mut stdin = libc::pollfd {
        fd: libc::STDIN_FILENO,
        events: 0,
        revents: 0,
    };
    loop {
        // SAFETY: the pointer is valid for the call, for one entry.
        if unsafe { libc::poll(&mut stdin, 1, -1) } > 0 {
            return true;
        }
        if std::io::Error::last_os_error().kind() != std::io::ErrorKind::Interrupted {
            return false;
        }
    }
}

/// Waits for EV_EOF. There poll reports no hang-up while unread data is left,
/// but kqueue flags the end of a pipe or socket whatever is still in it. The
/// filter is edge triggered so that unread data does not wake it again and
/// again: only new data or the end does.
#[cfg(any(target_vendor = "apple", target_os = "freebsd"))]
fn stdin_hung_up() -> bool {
    // SAFETY: `kqueue` takes no arguments; a negative result is checked.
    let queue = unsafe { libc::kqueue() };
    if queue < 0 {
        return false;
    }
    // SAFETY: an all-zero kevent is a valid value that every field is then set on.
    let mut watch: libc::kevent = unsafe { std::mem::zeroed() };
    watch.ident = libc::STDIN_FILENO as libc::uintptr_t;
    watch.filter = libc::EVFILT_READ;
    watch.flags = libc::EV_ADD | libc::EV_CLEAR;
    let mut changes = std::ptr::from_ref(&watch);
    let mut change_count = 1;
    let hung_up = loop {
        // SAFETY: as above.
        let mut event: libc::kevent = unsafe { std::mem::zeroed() };
        // SAFETY: `changes` points to `change_count` entries, `event` has room
        // for one, and a null timeout waits without end.
        let found = unsafe {
            libc::kevent(
                queue,
                changes,
                change_count,
                &mut event,
                1,
                std::ptr::null(),
            )
        };
        if found < 0 {
            if std::io::Error::last_os_error().kind() == std::io::ErrorKind::Interrupted {
                continue;
            }
            break false;
        }
        changes = std::ptr::null();
        change_count = 0;
        if found > 0 && event.flags & libc::EV_ERROR != 0 {
            break false;
        }
        if found > 0 && event.flags & libc::EV_EOF != 0 {
            break true;
        }
    };
    // SAFETY: the queue is this function's own and closed once.
    unsafe { libc::close(queue) };
    hung_up
}
