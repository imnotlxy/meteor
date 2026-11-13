//! Files and folders only this user may read: sessions, keys, decrypted
//! media. On Unix they are made so whatever the umask is; elsewhere the
//! platform's own data directories keep other users out.

use std::{fs::File, io, path::Path};

/// Creates `folder` and the folders above it that are missing, and tightens
/// it if it already exists, as the mode only applies to new ones.
pub fn create_private_folder(folder: &Path) -> io::Result<()> {
    let mut builder = std::fs::DirBuilder::new();
    builder.recursive(true);
    #[cfg(unix)]
    std::os::unix::fs::DirBuilderExt::mode(&mut builder, 0o700);
    builder.create(folder)?;
    make_private(folder)
}

/// Takes away what other users may do with `path`, which exists.
pub fn make_private(path: &Path) -> io::Result<()> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = if std::fs::metadata(path)?.is_dir() {
            0o700
        } else {
            0o600
        };
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(mode))
    }
    #[cfg(not(unix))]
    {
        let _ = path;
        Ok(())
    }
}

/// Creates a file only this user can read, failing if `path` exists. Even a
/// symbolic link there stops it, so nothing planted can redirect the write.
pub fn create_private_file(path: &Path) -> io::Result<File> {
    let mut options = File::options();
    options.write(true).create_new(true);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
    options.open(path)
}
