//! The ways out that come from outside and that nothing may hold up.
//!
//! SIGTERM has no signal handler: it stays blocked in every thread, and one
//! thread takes it with `sigwait`. The end of stdin is seen without reading,
//! because a saturated process does not read.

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
    // SAFETY: the set is valid, and the old mask is not asked for.
    unsafe {
        libc::pthread_sigmask(libc::SIG_BLOCK, &sigterm_set(), std::ptr::null_mut());
    }
}

/// Runs `action` on SIGTERM, on a thread of its own.
pub fn on_sigterm(action: impl FnOnce() + Send + 'static) {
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

/// Runs `action` once the writing end of stdin is closed, whether or not lines
/// are left to read.
pub fn on_stdin_hang_up(action: impl FnOnce() + Send + 'static) {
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

/// Waits for POLLHUP, which a poll for no events still reports.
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
