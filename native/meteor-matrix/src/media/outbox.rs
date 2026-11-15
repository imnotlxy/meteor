//! What goes out, until the server has it: one folder for each attachment,
//! which says what the send queue's rows refer to. A row of the queue is small
//! and durable, so all the bytes are kept here, and a restart finds them.
//!
//! Small files are copied here, as the app deletes its temporary files once a
//! message is queued and what a user picked may move. A large file stays where
//! it is, and has to look the same whenever it is read.

use super::{
    disk_cache::{create_private_file, create_private_folder},
    video_metadata::Blank,
};
use crate::send::unsent_attachment;
use meteor_dto::{ErrorCode, HubError};
use meteor_store::{SendKind, SendRow};
use ruma::{MxcUri, OwnedMxcUri, OwnedRoomId, OwnedTransactionId};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::{
    collections::HashSet,
    fs::File,
    io::{self, Read, Write},
    path::{Path, PathBuf},
    time::SystemTime,
};

/// What a message refers to while its media has no address on the server yet.
/// No server has this name, so it can't be mistaken for one of theirs.
const LOCAL_SERVER: &str = "send-queue.localhost";
/// A media id has no room for dots.
const THUMBNAIL_SUFFIX: &str = "_thumbnail";

const RECIPE: &str = "recipe.json";
const FILE: &str = "file";
const THUMBNAIL: &str = "thumbnail";

/// Below this, a copy costs little and a message keeps its place among the
/// room's other messages. At this size and above a file goes on its own, as it
/// would hold up everything behind it for as long as it takes.
pub(crate) const LARGE_FILE_BYTES: u64 = 32 << 20;

/// A file that is sent from where the user keeps it.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub(super) struct SourceFile {
    pub path: PathBuf,
    pub modified: Option<SystemTime>,
}

impl SourceFile {
    pub(super) fn inspect(path: &Path) -> io::Result<Self> {
        Ok(Self {
            path: path.to_owned(),
            modified: std::fs::metadata(path)?.modified().ok(),
        })
    }

    /// Whether `file` still is what the user sent, of `size` bytes.
    pub(super) fn is_unchanged(&self, file: &File, size: u64) -> io::Result<bool> {
        let metadata = file.metadata()?;
        Ok(metadata.len() == size && metadata.modified().ok() == self.modified)
    }
}

/// The thumbnail that goes with an attachment.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub(super) struct StagedThumbnail {
    pub size: u64,
    pub mime_type: String,
}

/// Everything about an attachment that isn't its bytes: enough to upload it,
/// and to send it all over again after a cancel.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Recipe {
    /// The name of the folder.
    pub(super) id: String,
    pub(super) room_id: OwnedRoomId,
    pub(super) message_transaction: OwnedTransactionId,
    pub(super) file_name: String,
    pub(super) size: u64,
    pub(super) mime_type: String,
    /// Where the file is when it isn't in the folder.
    pub(super) source: Option<SourceFile>,
    pub(super) thumbnail: Option<StagedThumbnail>,
    /// What of the file is left out as it is read, such as the metadata of a
    /// video.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub(super) blanks: Vec<Blank>,
    /// The content of the message with local addresses.
    pub(super) message: Value,
}

impl Recipe {
    /// What the file's upload doesn't wait for in the room, nor holds up.
    pub fn is_large(&self) -> bool {
        self.size >= LARGE_FILE_BYTES
    }

    pub fn message_transaction(&self) -> &OwnedTransactionId {
        &self.message_transaction
    }

    pub fn room_id(&self) -> &OwnedRoomId {
        &self.room_id
    }

    pub fn message(&self) -> &Value {
        &self.message
    }

    /// What the message's row of the send queue knows its attachment by.
    pub fn folder(&self) -> &str {
        &self.id
    }

    /// What the upload's row of the send queue says.
    pub fn row_content(&self) -> Value {
        serde_json::json!({ "upload": self.id })
    }
}

/// The folder an upload's row names.
pub(super) fn upload_of_row(content: &Value) -> Option<&str> {
    content["upload"].as_str()
}

/// The folder of an upload's row, in the row's own encoding.
pub(super) fn folder_of_upload_row(row: &SendRow) -> Option<String> {
    let request: Value = serde_json::from_slice(&row.payload).ok()?;
    upload_of_row(&request["content"]).map(str::to_owned)
}

/// What the rows of the send queue still need of the outbox.
pub(super) fn folders_of_rows(rows: &[SendRow]) -> HashSet<String> {
    let uploads = rows.iter().filter(|row| row.kind == SendKind::Upload);
    let uploading = uploads.filter_map(folder_of_upload_row);
    let unsent = rows.iter().filter_map(unsent_attachment);
    uploading.chain(unsent).collect()
}

/// The address a message has for its file until the server gave it one.
pub(super) fn local_file_uri(id: &str) -> OwnedMxcUri {
    OwnedMxcUri::from(format!("mxc://{LOCAL_SERVER}/{id}"))
}

/// Like [`local_file_uri`], for the thumbnail.
pub(super) fn local_thumbnail_uri(id: &str) -> OwnedMxcUri {
    OwnedMxcUri::from(format!("mxc://{LOCAL_SERVER}/{id}{THUMBNAIL_SUFFIX}"))
}

/// An id that names no folder of the outbox.
#[derive(Debug, thiserror::Error)]
#[error("not the name of an attachment's folder")]
struct NotAFolder;

/// The folders of an account's attachments.
pub(super) struct Outbox {
    root: PathBuf,
}

impl Outbox {
    pub(super) fn new(root: PathBuf) -> Self {
        Self { root }
    }

    /// An id reaches this from a row of the send queue, from an address in a
    /// message and from what an older build left, so it is taken for a name
    /// only when it is one a local address has room for. That leaves nothing
    /// that leads to another folder.
    fn folder(&self, id: &str) -> io::Result<PathBuf> {
        let is_media_id = |id: &str| {
            id.bytes()
                .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_'))
        };
        if id.is_empty() || !is_media_id(id) {
            return Err(io::Error::new(io::ErrorKind::InvalidInput, NotAFolder));
        }
        Ok(self.root.join(id))
    }

    /// Whether attachment `id` can have a folder here.
    pub(super) fn has_room_for(&self, id: &str) -> bool {
        self.folder(id).is_ok()
    }

    /// In the folder, or wherever the user keeps it.
    pub(super) fn file_path(&self, recipe: &Recipe) -> io::Result<PathBuf> {
        match &recipe.source {
            Some(source) => Ok(source.path.clone()),
            None => Ok(self.folder(&recipe.id)?.join(FILE)),
        }
    }

    pub(super) fn thumbnail_path(&self, id: &str) -> io::Result<PathBuf> {
        Ok(self.folder(id)?.join(THUMBNAIL))
    }

    /// A new folder for attachment `id`.
    pub(super) fn create(&self, id: &str) -> io::Result<()> {
        let folder = self.folder(id)?;
        create_private_folder(&self.root)?;
        create_private_folder(&folder)
    }

    pub(super) fn store_file(&self, id: &str, bytes: &[u8]) -> io::Result<()> {
        write_durably(&self.folder(id)?.join(FILE), bytes)
    }

    pub(super) fn store_thumbnail(&self, id: &str, bytes: &[u8]) -> io::Result<()> {
        write_durably(&self.thumbnail_path(id)?, bytes)
    }

    /// Copies exactly `size` bytes of `file`, which fails on one that grew or
    /// shrunk since it was measured.
    pub(super) fn copy_file(&self, id: &str, file: &File, size: u64) -> io::Result<bool> {
        let path = self.folder(id)?.join(FILE);
        let mut target = create_private_file(&path)?;
        let copied = io::copy(&mut file.take(size + 1), &mut target)?;
        target.sync_all()?;
        Ok(copied == size)
    }

    /// Goes to disk before the rows that refer to it.
    pub(super) fn write_recipe(&self, recipe: &Recipe) -> io::Result<()> {
        let encoded = serde_json::to_vec(recipe).map_err(io::Error::other)?;
        let folder = self.folder(&recipe.id)?;
        let staged = folder.join(format!("{RECIPE}.new"));
        write_durably(&staged, &encoded)?;
        std::fs::rename(staged, folder.join(RECIPE))
    }

    pub(super) fn recipe(&self, id: &str) -> io::Result<Recipe> {
        let encoded = std::fs::read(self.folder(id)?.join(RECIPE))?;
        serde_json::from_slice(&encoded).map_err(io::Error::other)
    }

    pub(super) fn remove(&self, id: &str) {
        if let Err(error) = self.folder(id).and_then(std::fs::remove_dir_all)
            && error.kind() != io::ErrorKind::NotFound
        {
            eprintln!("meteor: removing what was sent failed: {error}");
        }
    }

    /// Removes the folders no row refers to, which is everything of an
    /// attachment that was sent or cancelled when the app quit.
    pub(super) fn keep_only(&self, used: &HashSet<String>) {
        let Ok(folders) = std::fs::read_dir(&self.root) else {
            return;
        };
        for folder in folders.flatten() {
            let name = folder.file_name();
            if name.to_str().is_none_or(|name| !used.contains(name)) {
                let _ = std::fs::remove_dir_all(folder.path());
            }
        }
    }

    /// Where the bytes behind a local address are, if `uri` is one.
    pub(super) fn local_file(&self, uri: &MxcUri) -> Option<Result<PathBuf, HubError>> {
        let (server, media_id) = uri.parts().ok()?;
        if server.as_str() != LOCAL_SERVER {
            return None;
        }
        let path = match media_id.strip_suffix(THUMBNAIL_SUFFIX) {
            Some(id) => self.thumbnail_path(id),
            None => self
                .recipe(media_id)
                .and_then(|recipe| self.file_path(&recipe)),
        };
        Some(path.map_err(|_| HubError::new(ErrorCode::NotFound, "The attachment is gone")))
    }
}

fn write_durably(path: &Path, bytes: &[u8]) -> io::Result<()> {
    let mut file = create_private_file(path)?;
    file.write_all(bytes)?;
    file.sync_all()
}

#[cfg(test)]
#[path = "outbox_tests.rs"]
mod tests;
