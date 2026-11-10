//! The GStreamer the Windows app carries: its libraries and plugins lie next
//! to the executable, put there by the package's build hook.
//!
//! GStreamer looks for plugins in a directory of their own and would try to
//! load every library of the app as one, so the bundled plugins are loaded
//! by name instead, and nothing is scanned. A GStreamer installed on the
//! machine is kept out, as its plugins belong to another version.

#[cfg(target_os = "windows")]
use gstreamer as gst;
#[cfg(target_os = "windows")]
use std::path::{Path, PathBuf};

const CORE_LIBRARY: &str = "gstreamer-1.0-0.dll";

/// Whether a file next to the executable is a GStreamer plugin: those are
/// `gst<name>.dll`, while GStreamer's libraries carry their API version, as
/// in `gstvideo-1.0-0.dll`.
pub fn is_plugin(file_name: &str) -> bool {
    let name = file_name.to_ascii_lowercase();
    name.starts_with("gst") && name.ends_with(".dll") && !name.contains("-1.0-")
}

/// Keeps GStreamer from scanning for plugins when the app carries its own,
/// and tells where they are. Called before GStreamer initializes.
#[cfg(target_os = "windows")]
pub fn prepare() -> Option<PathBuf> {
    let directory = std::env::current_exe().ok()?.parent()?.to_path_buf();
    if !directory.join(CORE_LIBRARY).exists() {
        // Tests and tools run on the GStreamer installed for development,
        // which finds its own plugins.
        return None;
    }
    let registry = std::env::temp_dir().join("meteor-gstreamer-registry.bin");
    // SAFETY: Windows keeps the environment behind a lock of its own, and
    // GLib reads it through the same API.
    unsafe {
        std::env::set_var("GST_PLUGIN_SYSTEM_PATH_1_0", "");
        std::env::remove_var("GST_PLUGIN_PATH_1_0");
        std::env::remove_var("GST_PLUGIN_PATH");
        // The default registry is shared with any GStreamer installed.
        std::env::set_var("GST_REGISTRY_1_0", registry);
    }
    Some(directory)
}

/// Loads every bundled plugin. One that does not load only leaves the
/// formats it would have played unplayable.
#[cfg(target_os = "windows")]
pub fn load_plugins(directory: &Path) {
    let Ok(entries) = std::fs::read_dir(directory) else {
        return;
    };
    for entry in entries.flatten() {
        if entry.file_name().to_str().is_some_and(is_plugin) {
            let _ = gst::Plugin::load_file(entry.path());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn plugins_are_told_from_libraries() {
        assert!(is_plugin("gstcoreelements.dll"));
        assert!(is_plugin("gstlibav.dll"));
        assert!(is_plugin("GstPlayback.DLL"));
        assert!(!is_plugin(CORE_LIBRARY));
        assert!(!is_plugin("gstvideo-1.0-0.dll"));
        assert!(!is_plugin("glib-2.0-0.dll"));
        assert!(!is_plugin("flutter_windows.dll"));
        assert!(!is_plugin("gstcoreelements.pdb"));
    }
}
