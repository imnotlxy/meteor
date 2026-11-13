/// Sets the umask of the test's process to the common `022`, under which
/// files and folders are readable by everyone unless made private. Without
/// it, a test of privacy passes on a machine whose umask already keeps
/// everything private. Each test runs in a process of its own, see #377.
pub fn let_others_read_new_files() {
    // SAFETY: umask only swaps the process's mask and cannot fail.
    unsafe {
        libc::umask(0o022);
    }
}
