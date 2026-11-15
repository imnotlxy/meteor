//! An attachment the SDK's send queue held, going into the outbox. Goes away
//! with [`crate::import`].

use super::outbox::{Outbox, Recipe, StagedThumbnail, local_file_uri, local_thumbnail_uri};
use ruma::{OwnedRoomId, OwnedTransactionId};
use serde_json::{Value, json};
use std::{io, path::Path};

pub(crate) struct ImportedAttachment {
    pub room_id: OwnedRoomId,
    pub message_transaction: OwnedTransactionId,
    pub mime_type: String,
    /// The message as the SDK showed it, with its addresses of the same form.
    pub message: Value,
    pub file: Vec<u8>,
    /// Its bytes and type.
    pub thumbnail: Option<(Vec<u8>, String)>,
}

/// The message with the addresses this outbox goes by. A thumbnail that is
/// gone is no reason to hold the message back, so it goes without.
fn with_local_addresses(mut message: Value, id: &str, has_thumbnail: bool) -> Value {
    message["url"] = json!(local_file_uri(id));
    if let Some(info) = message["info"].as_object_mut() {
        if has_thumbnail {
            info.insert("thumbnail_url".to_owned(), json!(local_thumbnail_uri(id)));
        } else {
            info.remove("thumbnail_url");
            info.remove("thumbnail_info");
        }
    }
    message
}

/// Stores the attachment in the outbox below `media`, in a folder named by its
/// message, so that an import that starts over finds what it left and replaces
/// it. There is none for a transaction no folder can be named by, which this
/// app and the SDK never made.
pub(crate) fn stage_imported(
    media: &Path,
    attachment: ImportedAttachment,
) -> io::Result<Option<Recipe>> {
    let outbox = Outbox::new(media.join("outbox"));
    let id = attachment.message_transaction.to_string();
    if !outbox.has_room_for(&id) {
        return Ok(None);
    }
    outbox.remove(&id);
    outbox.create(&id)?;
    outbox.store_file(&id, &attachment.file)?;
    let thumbnail = match attachment.thumbnail {
        Some((bytes, mime_type)) => {
            outbox.store_thumbnail(&id, &bytes)?;
            Some(StagedThumbnail {
                size: bytes.len() as u64,
                mime_type,
            })
        }
        None => None,
    };
    let message = with_local_addresses(attachment.message, &id, thumbnail.is_some());
    let file_name = message["filename"]
        .as_str()
        .or_else(|| message["body"].as_str())
        .unwrap_or_default()
        .to_owned();
    let recipe = Recipe {
        id,
        room_id: attachment.room_id,
        message_transaction: attachment.message_transaction,
        file_name,
        size: attachment.file.len() as u64,
        mime_type: attachment.mime_type,
        source: None,
        thumbnail,
        blanks: Vec::new(),
        message,
    };
    outbox.write_recipe(&recipe)?;
    Ok(Some(recipe))
}

#[cfg(test)]
#[path = "imported_tests.rs"]
mod tests;
