//! What the SDK's send queue had not got out yet. A request keeps its
//! transaction ID, so one that reached the server just before the upgrade
//! does not go out twice.

use super::{
    ImportError, LegacyHandle,
    legacy::{LegacyDependent, LegacySend},
    rooms::ImportedRooms,
    sdk_types::{
        DependentQueuedRequestKind, FinishUploadThumbnailInfo, QueueWedgeError, QueuedRequestKind,
        SentMediaInfo, SentRequestKey, SerializableEventContent,
    },
};
use crate::accounts::layout::AccountDir;
use crate::media::{ImportedAttachment, stage_imported};
use crate::send::{QueuedRequest, SendFailure, Target};
use meteor_store::{SendDependencyKind, SendKind, SendRow, SendStage, Store};
use ruma::{
    MilliSecondsSinceUnixEpoch, OwnedRoomId, OwnedTransactionId, TransactionId, UInt,
    events::room::MediaSource,
};
use serde_json::{Value, json};
use std::collections::BTreeMap;

const MESSAGE: &str = "m.room.message";
const REACTION: &str = "m.reaction";
const REDACTION: &str = "m.room.redaction";
const FILE_FORMAT: &str = "file";

/// What goes into the room's queue, in order.
#[derive(Default)]
struct RoomQueue {
    rows: Vec<SendRow>,
    dependencies: Vec<(OwnedTransactionId, OwnedTransactionId, SendDependencyKind)>,
    next_seq: i64,
}

fn queued_at(created_at: Option<i64>) -> MilliSecondsSinceUnixEpoch {
    let at = created_at.and_then(|at| UInt::new(u64::try_from(at).ok()?));
    at.map_or_else(MilliSecondsSinceUnixEpoch::now, MilliSecondsSinceUnixEpoch)
}

/// The SDK told the user the same things in other words. Unlike the rest of
/// its queue it keeps this as MessagePack.
fn failure_of(wedge_reason: Option<&[u8]>) -> Option<SendFailure> {
    let reason = rmp_serde::from_slice::<QueueWedgeError>(wedge_reason?);
    Some(match reason {
        Ok(
            QueueWedgeError::InsecureDevices { .. }
            | QueueWedgeError::IdentityViolations { .. }
            | QueueWedgeError::CrossVerificationRequired,
        ) => SendFailure::Encryption,
        Ok(QueueWedgeError::MissingMediaContent) => SendFailure::FileChanged,
        Ok(QueueWedgeError::InvalidMimeType { .. } | QueueWedgeError::GenericApiError { .. })
        | Err(_) => SendFailure::Refused,
    })
}

fn kind_of_event(event_type: &str) -> SendKind {
    match event_type {
        REACTION => SendKind::Reaction,
        _ => SendKind::Message,
    }
}

impl RoomQueue {
    fn push(
        &mut self,
        room_id: &OwnedRoomId,
        txn_id: OwnedTransactionId,
        kind: SendKind,
        request: &QueuedRequest,
        failure: Option<SendFailure>,
        created_at: Option<i64>,
    ) {
        let Ok(payload) = request.encoded() else {
            return;
        };
        self.next_seq += 1;
        self.rows.push(SendRow {
            txn_id,
            room_id: room_id.clone(),
            seq: self.next_seq,
            kind,
            payload,
            stage: failure
                .as_ref()
                .map_or(SendStage::Queued, |_| SendStage::Failed),
            error: failure.as_ref().map(SendFailure::encoded),
            queued_at: queued_at(created_at),
        });
    }
}

/// The event a dependent request acts on, whichever way that one got.
fn target_of(dependent: &LegacyDependent) -> Option<Target> {
    match dependent.parent_key.as_deref() {
        Some(key) => match serde_json::from_slice(key).ok()? {
            SentRequestKey::Event { event_id, .. } => Some(Target::Event(event_id)),
            _ => None,
        },
        None => Some(Target::Pending(dependent.parent.as_str().into())),
    }
}

/// Leaves what the SDK would have gone on with, as its
/// `canonicalize_dependent_requests` does: of a parent's edits the last, which
/// takes the place of the first, and of a parent being redacted that alone.
fn canonical(
    dependents: Vec<(LegacyDependent, DependentQueuedRequestKind)>,
) -> Vec<(LegacyDependent, DependentQueuedRequestKind)> {
    let is_edit = |kind: &DependentQueuedRequestKind| {
        matches!(kind, DependentQueuedRequestKind::EditEvent { .. })
    };
    let is_redaction =
        |kind: &DependentQueuedRequestKind| matches!(kind, DependentQueuedRequestKind::RedactEvent);
    let mut by_parent: BTreeMap<String, Vec<_>> = BTreeMap::new();
    for (row, kind) in dependents {
        let kept = by_parent.entry(row.parent.clone()).or_default();
        if kept.iter().any(|(_, kind)| is_redaction(kind)) {
            continue;
        }
        if is_redaction(&kind) {
            kept.clear();
            kept.push((row, kind));
        } else if !is_edit(&kind) {
            kept.push((row, kind));
        } else if let Some(edit) = kept.iter_mut().find(|(_, kind)| is_edit(kind)) {
            *edit = (row, kind);
        } else {
            kept.insert(0, (row, kind));
        }
    }
    by_parent.into_values().flatten().collect()
}

/// The queue's rows before anything acts on them.
struct Parents {
    plain: Vec<(LegacySend, QueuedRequestKind)>,
    finishes: Vec<Finish>,
}

impl Parents {
    /// What the SDK does to a local echo: the message goes out as edited, under
    /// its own transaction ID. A file's message changes where the file is.
    fn apply_edit(&mut self, parent: &str, new_content: SerializableEventContent) {
        if let Some((row, kind)) = self
            .plain
            .iter_mut()
            .find(|(row, _)| row.transaction_id == parent)
        {
            *kind = QueuedRequestKind::Event {
                content: new_content,
            };
            row.wedge_reason = None;
            return;
        }
        let (raw, _) = new_content.raw();
        let value = raw.deserialize_as_unchecked::<Value>();
        if let (Some(finish), Ok(value)) = (
            self.finishes
                .iter_mut()
                .find(|finish| finish.event_txn == parent),
            value,
        ) {
            finish.content = value;
        }
    }

    /// A message that never went out needs no redaction: it just doesn't go,
    /// with its file, whose rows come from its [`Finish`].
    fn cancel(&mut self, parent: &str) {
        self.plain.retain(|(row, _)| row.transaction_id != parent);
        self.finishes.retain(|finish| finish.event_txn != parent);
    }
}

fn relates_to(content: &mut Value, target: &Target) {
    if let Target::Event(event_id) = target {
        content["m.relates_to"]["event_id"] = json!(event_id);
    }
}

/// The edit as it goes to the server, from the content the SDK meant to
/// replace the message with.
fn replacement(new_content: Value, target: &Target) -> Value {
    let body = new_content["body"].as_str().unwrap_or_default();
    let mut content = json!({
        "msgtype": new_content["msgtype"],
        "body": format!("* {body}"),
        "m.relates_to": { "rel_type": "m.replace" },
    });
    content["m.new_content"] = new_content;
    relates_to(&mut content, target);
    content
}

fn reaction_to(key: &str, target: &Target) -> Value {
    let mut content = json!({ "m.relates_to": { "rel_type": "m.annotation", "key": key } });
    relates_to(&mut content, target);
    content
}

fn set_source(content: &mut Value, plain: &str, encrypted: &str, source: &MediaSource) {
    let Some(object) = content.as_object_mut() else {
        return;
    };
    object.remove(plain);
    object.remove(encrypted);
    match source {
        MediaSource::Plain(uri) => object.insert(plain.to_owned(), json!(uri)),
        MediaSource::Encrypted(file) => object.insert(encrypted.to_owned(), json!(file)),
    };
}

/// A message whose file reached the server: all that is left is the message.
fn with_uploaded_media(mut content: Value, sent: &SentMediaInfo) -> Value {
    set_source(&mut content, "url", "file", &sent.file);
    if let Some(thumbnail) = &sent.thumbnail {
        set_source(
            &mut content["info"],
            "thumbnail_url",
            "thumbnail_file",
            thumbnail,
        );
    }
    content
}

fn is_encrypted_media(sent: &SentMediaInfo) -> bool {
    matches!(sent.file, MediaSource::Encrypted(_))
}

struct Upload {
    content_type: String,
    uri: String,
    failure: Option<SendFailure>,
}

/// The file of a media upload, and the thumbnail's address for those that had
/// one: the upload rows were two steps, which the new queue doesn't need.
#[derive(Default)]
struct Uploads {
    by_txn: BTreeMap<String, Upload>,
}

fn source_uri(source: &MediaSource) -> Option<String> {
    match source {
        MediaSource::Plain(uri) => Some(uri.to_string()),
        MediaSource::Encrypted(_) => None,
    }
}

async fn attachment_bytes(
    legacy: &LegacyHandle,
    uri: String,
) -> Result<Option<Vec<u8>>, ImportError> {
    legacy
        .read(move |legacy| legacy.media(&uri, FILE_FORMAT))
        .await
}

struct Finish {
    event_txn: OwnedTransactionId,
    content: Value,
    file_upload: OwnedTransactionId,
    thumbnail: Option<FinishUploadThumbnailInfo>,
    parent_key: Option<Vec<u8>>,
    created_at: Option<i64>,
}

/// Moves a message with its file over: the bytes into the outbox, and its two
/// rows into the queue. One whose file the media store lost could not have
/// gone out with the SDK either.
async fn import_attachment(
    dir: &AccountDir,
    legacy: &LegacyHandle,
    room_id: &OwnedRoomId,
    queue: &mut RoomQueue,
    uploads: &Uploads,
    finish: Finish,
) -> Result<(), ImportError> {
    let sent =
        finish
            .parent_key
            .as_deref()
            .and_then(|key| match serde_json::from_slice(key).ok()? {
                SentRequestKey::Media(sent) => Some(sent),
                _ => None,
            });
    if let Some(sent) = sent {
        let mut request = QueuedRequest::new(MESSAGE, with_uploaded_media(finish.content, &sent));
        request.holds_keys = is_encrypted_media(&sent);
        let at = finish.created_at;
        queue.push(
            room_id,
            finish.event_txn,
            SendKind::Message,
            &request,
            None,
            at,
        );
        return Ok(());
    }
    let Some(upload) = uploads.by_txn.get(finish.file_upload.as_str()) else {
        eprintln!("meteor: an unsent attachment has no upload left, dropping it");
        return Ok(());
    };
    let Some(file) = attachment_bytes(legacy, upload.uri.clone()).await? else {
        eprintln!("meteor: an unsent attachment lost its file, dropping it");
        return Ok(());
    };
    let thumbnail = match finish
        .thumbnail
        .as_ref()
        .and_then(|info| uploads.by_txn.get(info.txn.as_str()))
    {
        Some(thumbnail) => attachment_bytes(legacy, thumbnail.uri.clone())
            .await?
            .map(|bytes| (bytes, thumbnail.content_type.clone())),
        None => None,
    };
    let staged = stage_imported(
        &dir.native().join("media"),
        ImportedAttachment {
            room_id: room_id.clone(),
            message_transaction: finish.event_txn.clone(),
            mime_type: upload.content_type.clone(),
            message: finish.content,
            file,
            thumbnail,
        },
    )?;
    let Some(recipe) = staged else {
        eprintln!("meteor: an unsent attachment has a transaction no folder goes by, dropping it");
        return Ok(());
    };
    let upload_request = QueuedRequest::new("", recipe.row_content());
    let message_request = QueuedRequest::new(MESSAGE, recipe.message().clone())
        .with_attachment(recipe.folder().to_owned());
    let at = finish.created_at;
    let upload_txn = TransactionId::new();
    let failure = upload.failure.clone();
    queue.push(
        room_id,
        upload_txn.clone(),
        SendKind::Upload,
        &upload_request,
        failure.clone(),
        at,
    );
    queue.push(
        room_id,
        finish.event_txn.clone(),
        SendKind::Message,
        &message_request,
        failure,
        at,
    );
    queue
        .dependencies
        .push((upload_txn, finish.event_txn, SendDependencyKind::Upload));
    Ok(())
}

fn import_plain_row(
    room_id: &OwnedRoomId,
    queue: &mut RoomQueue,
    row: &LegacySend,
    kind: QueuedRequestKind,
) {
    let failure = failure_of(row.wedge_reason.as_deref());
    let txn_id = OwnedTransactionId::from(row.transaction_id.as_str());
    match kind {
        QueuedRequestKind::Event { content } => {
            let (raw, event_type) = content.raw();
            let Ok(value) = raw.deserialize_as_unchecked::<Value>() else {
                return;
            };
            let request = QueuedRequest::new(event_type, value);
            let kind = kind_of_event(event_type);
            queue.push(room_id, txn_id, kind, &request, failure, row.created_at);
        }
        QueuedRequestKind::Redaction { redacts, reason } => {
            let content = reason.map_or_else(|| json!({}), |reason| json!({ "reason": reason }));
            let request = QueuedRequest::new(REDACTION, content).acting_on(Target::Event(redacts));
            queue.push(
                room_id,
                txn_id,
                SendKind::Redaction,
                &request,
                failure,
                row.created_at,
            );
        }
        QueuedRequestKind::MediaUpload { .. } => {}
    }
}

/// Queues what acts on an event that is out already, or a reaction to a
/// message that is yet to go.
fn import_acting_row(
    room_id: &OwnedRoomId,
    queue: &mut RoomQueue,
    dependent: &LegacyDependent,
    kind: DependentQueuedRequestKind,
) {
    let Some(target) = target_of(dependent) else {
        return;
    };
    let (send_kind, request) = match kind {
        DependentQueuedRequestKind::EditEvent { new_content } => {
            let (raw, event_type) = new_content.raw();
            let Ok(value) = raw.deserialize_as_unchecked::<Value>() else {
                return;
            };
            (
                SendKind::Edit,
                QueuedRequest::new(event_type, replacement(value, &target)),
            )
        }
        DependentQueuedRequestKind::ReactEvent { key } => (
            SendKind::Reaction,
            QueuedRequest::new(REACTION, reaction_to(&key, &target)),
        ),
        DependentQueuedRequestKind::RedactEvent => (
            SendKind::Redaction,
            QueuedRequest::new(REDACTION, json!({})),
        ),
        _ => return,
    };
    let child = OwnedTransactionId::from(dependent.own.as_str());
    if let Target::Pending(parent) = &target {
        queue
            .dependencies
            .push((parent.clone(), child.clone(), SendDependencyKind::Event));
    }
    let request = request.acting_on(target);
    queue.push(
        room_id,
        child,
        send_kind,
        &request,
        None,
        dependent.created_at,
    );
}

async fn import_room_queue(
    dir: &AccountDir,
    legacy: &LegacyHandle,
    store: &Store,
    room_id: &OwnedRoomId,
) -> Result<(), ImportError> {
    let read_room = room_id.clone();
    let (rows, dependents) = legacy
        .read(move |legacy| {
            Ok((
                legacy.queue(read_room.as_str())?,
                legacy.dependents(read_room.as_str())?,
            ))
        })
        .await?;
    if rows.is_empty() && dependents.is_empty() {
        return Ok(());
    }
    let mut queue = RoomQueue::default();
    let mut uploads = Uploads::default();
    let plain: Vec<_> = rows
        .into_iter()
        .filter_map(|row| {
            let kind = serde_json::from_slice::<QueuedRequestKind>(&row.content).ok()?;
            Some((row, kind))
        })
        .collect();
    let dependents: Vec<_> = dependents
        .into_iter()
        .filter_map(|row| {
            let kind = serde_json::from_slice::<DependentQueuedRequestKind>(&row.content).ok()?;
            Some((row, kind))
        })
        .collect();
    let dependents = canonical(dependents);
    for (row, kind) in &plain {
        if let QueuedRequestKind::MediaUpload {
            content_type,
            cache_key,
            ..
        } = kind
            && let Some(uri) = source_uri(&cache_key.source)
        {
            let failure = failure_of(row.wedge_reason.as_deref());
            uploads.by_txn.insert(
                row.transaction_id.clone(),
                Upload {
                    content_type: content_type.clone(),
                    uri,
                    failure,
                },
            );
        }
    }
    let mut parents = Parents {
        plain,
        finishes: Vec::new(),
    };
    let mut acting = Vec::new();
    for (row, kind) in dependents {
        match kind {
            DependentQueuedRequestKind::UploadFileOrThumbnail {
                content_type,
                cache_key,
                ..
            } => {
                if let Some(uri) = source_uri(&cache_key.source) {
                    let upload = Upload {
                        content_type,
                        uri,
                        failure: None,
                    };
                    uploads.by_txn.insert(row.own.clone(), upload);
                }
            }
            DependentQueuedRequestKind::FinishUpload {
                local_echo,
                file_upload,
                thumbnail_info,
                extra_content,
            } => {
                let Ok(mut content) = serde_json::to_value(&local_echo) else {
                    continue;
                };
                for (key, value) in extra_content.into_iter().flatten() {
                    content[key] = value;
                }
                parents.finishes.push(Finish {
                    event_txn: row.own.as_str().into(),
                    content,
                    file_upload,
                    thumbnail: thumbnail_info,
                    parent_key: row.parent_key.clone(),
                    created_at: row.created_at,
                });
            }
            other => acting.push((row, other)),
        }
    }
    let mut remote = Vec::new();
    for (row, kind) in acting {
        match kind {
            DependentQueuedRequestKind::EditEvent { new_content } if row.parent_key.is_none() => {
                parents.apply_edit(&row.parent, new_content);
            }
            DependentQueuedRequestKind::RedactEvent if row.parent_key.is_none() => {
                parents.cancel(&row.parent);
            }
            other => remote.push((row, other)),
        }
    }
    for (row, kind) in parents.plain {
        import_plain_row(room_id, &mut queue, &row, kind);
    }
    for (row, kind) in remote {
        import_acting_row(room_id, &mut queue, &row, kind);
    }
    for finish in parents.finishes {
        import_attachment(dir, legacy, room_id, &mut queue, &uploads, finish).await?;
    }
    store
        .write_durable(move |tx| {
            for row in &queue.rows {
                tx.put_send(row)?;
            }
            for (parent, child, kind) in &queue.dependencies {
                tx.add_send_dependency(parent, child, *kind)?;
            }
            Ok(())
        })
        .await?;
    Ok(())
}

pub(super) async fn import_send_queue(
    dir: &AccountDir,
    legacy: &LegacyHandle,
    store: &Store,
    rooms: &ImportedRooms,
) -> Result<(), ImportError> {
    for room_id in rooms.keys() {
        import_room_queue(dir, legacy, store, room_id).await?;
    }
    Ok(())
}

#[cfg(test)]
#[path = "queue_tests.rs"]
mod tests;
