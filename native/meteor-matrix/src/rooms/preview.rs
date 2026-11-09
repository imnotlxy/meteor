//! Which event previews a room. The room remembers the event, not the words:
//! those are worked out when the row is encoded, so a new name of the sender
//! or a late decryption shows without touching the choice.
//!
//! The choice applies what the timeline's last message goes by, or opening a
//! room would swap its preview and reorder the list. An edit or a redaction
//! comes after the event it applies to, so walking newest first meets it
//! before that event and carries it along.

use super::{
    account::AccountView,
    event_log::{
        Walked, effective_raw, effective_type, is_undecrypted, is_undecrypted_reaction,
        redaction_target, walk_newest_first,
    },
    push::RoomPush,
    row::encoded,
    rules::{RenderedPreview, RoomRules},
};
use crate::ops::{now, ringing_kind};
use meteor_dto::{MessagePreviewData, RoomMessageBriefData};
use meteor_rules::highlights::current_event;
use meteor_store::{
    MemberRow, PreviewStatus, ReadTx, ReplayableTx, RoomRow as StoredRoom, StoreError, StoredEvent,
};
use ruma::{
    EventId, MilliSecondsSinceUnixEpoch, OwnedEventId, OwnedUserId, RoomId, UserId,
    events::{
        AnySyncTimelineEvent, StateEventType, TimelineEventType,
        relation::RelationType,
        room::member::{MembershipState, RoomMemberEventContent},
    },
    serde::Raw,
};
use serde::{Deserialize, Serialize};
use std::{
    collections::{BTreeMap, BTreeSet},
    ops::ControlFlow,
};

/// Where a preview comes from. A new kind of preview is a new variant, with
/// nothing to change in the store.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case", tag = "kind")]
pub(crate) enum PreviewSource {
    Message {
        event_id: OwnedEventId,
        /// The edit in effect, the newest valid one.
        edit: Option<OwnedEventId>,
    },
    State {
        event_id: OwnedEventId,
    },
    /// An edit whose original is not stored: until that arrives the edit
    /// can't be checked, so the room says a message exists and no more.
    UnresolvedEdit {
        target: OwnedEventId,
        edit: OwnedEventId,
        /// The server was asked and has no such event for this user.
        original_unavailable: bool,
    },
    Invite {
        inviter: Option<OwnedUserId>,
        at: MilliSecondsSinceUnixEpoch,
    },
}

impl PreviewSource {
    fn of(room: &StoredRoom) -> Option<Self> {
        serde_json::from_slice(room.preview.as_deref()?).ok()
    }
}

/// What the stored events say about the room's preview.
#[derive(Debug, PartialEq, Eq)]
pub(crate) struct PreviewChoice {
    pub(crate) source: Option<PreviewSource>,
    pub(crate) status: PreviewStatus,
}

/// An edit the walk met, for as long as it hasn't met what it edits.
#[derive(Clone)]
struct OrphanEdit {
    ts: MilliSecondsSinceUnixEpoch,
    edit: OwnedEventId,
}

#[derive(Default)]
struct Scan {
    orphans: BTreeMap<OwnedEventId, OrphanEdit>,
    redacted: BTreeSet<OwnedEventId>,
}

impl Scan {
    /// The targets of the edits left over, the one edited last first.
    fn orphans_latest_first(&self) -> Vec<(OwnedEventId, OrphanEdit)> {
        let mut orphans: Vec<_> = self
            .orphans
            .iter()
            .filter(|(target, _)| !self.redacted.contains(*target))
            .map(|(target, orphan)| (target.clone(), orphan.clone()))
            .collect();
        orphans.sort_by(|(_, a), (_, b)| (b.ts, &b.edit).cmp(&(a.ts, &a.edit)));
        orphans
    }

    fn note_orphan(&mut self, target: OwnedEventId, edit: &StoredEvent) {
        let orphan = self.orphans.entry(target).or_insert_with(|| OrphanEdit {
            ts: edit.ts,
            edit: edit.event_id.clone(),
        });
        if (edit.ts, &edit.event_id) > (orphan.ts, &orphan.edit) {
            orphan.ts = edit.ts;
            orphan.edit = edit.event_id.clone();
        }
    }

    /// The source `event` gives, or `None` when the walk has to go on.
    fn visit(
        &mut self,
        tx: &ReadTx<'_>,
        event: &StoredEvent,
        rules: &RoomRules,
        account: &AccountView,
    ) -> Result<Option<PreviewSource>, StoreError> {
        self.orphans.remove(&event.event_id);
        if let Some(target) = redaction_target(event) {
            self.redacted.insert(target);
            return Ok(None);
        }
        if account.ignored.contains(&event.sender) {
            return Ok(None);
        }
        if self.redacted.contains(&event.event_id) || event.redacted {
            return Ok(None);
        }
        if event.thread_root.is_some() {
            return Ok(None);
        }
        if is_undecrypted_reaction(event) {
            return Ok(None);
        }
        // An edit's relation is in the clear too: it goes to what it edits
        // whether or not its key has come.
        let undecrypted = is_undecrypted(event);
        let is_message = undecrypted || effective_type(event) == TimelineEventType::RoomMessage;
        if is_message && event.rel_type == Some(RelationType::Replacement) {
            if let Some(target) = event.relates_to.clone() {
                self.note_orphan(target, event);
            }
            return Ok(None);
        }
        if undecrypted {
            return Ok(Some(PreviewSource::Message {
                event_id: event.event_id.clone(),
                edit: None,
            }));
        }
        let edits = tx.related_events(
            &event.room_id,
            &event.event_id,
            Some(&RelationType::Replacement),
        )?;
        let countable = edits
            .iter()
            .filter(|edit| !self.redacted.contains(&edit.event_id));
        let edit = rules.latest_edit(event, countable);
        Ok(rules.preview(event, edit).map(|preview| match preview {
            RenderedPreview::RoomEvent(_) => PreviewSource::State {
                event_id: event.event_id.clone(),
            },
            RenderedPreview::Message(_) => PreviewSource::Message {
                event_id: event.event_id.clone(),
                edit: edit.map(|edit| edit.event_id.clone()),
            },
        }))
    }
}

fn was_found_unavailable(room: &StoredRoom, target: &EventId) -> bool {
    matches!(
        PreviewSource::of(room),
        Some(PreviewSource::UnresolvedEdit { target: known, original_unavailable: true, .. })
            if known == target
    )
}

/// What the edits the walk could not place give. Originals fetched on their
/// own are stored outside of the timeline's order, so the walk can't reach
/// them; they count like any other, and an edit that fails its checks leaves
/// the original as it was. The first original that isn't stored makes for the
/// placeholder: only asking for it can settle the room.
fn resolve_orphans(
    tx: &ReadTx<'_>,
    room: &StoredRoom,
    scan: &mut Scan,
    history_missing: bool,
    rules: &RoomRules,
    account: &AccountView,
) -> Result<Option<PreviewChoice>, StoreError> {
    for (target, orphan) in scan.orphans_latest_first() {
        if let Some(original) = tx.event(&room.room_id, &target)? {
            if let Some(source) = scan.visit(tx, &original, rules, account)? {
                return Ok(Some(PreviewChoice {
                    source: Some(source),
                    status: PreviewStatus::Known,
                }));
            }
            continue;
        }
        let original_unavailable = was_found_unavailable(room, &target);
        return Ok(Some(PreviewChoice {
            status: if original_unavailable && !history_missing {
                PreviewStatus::Known
            } else {
                PreviewStatus::NeedsBackfill
            },
            source: Some(PreviewSource::UnresolvedEdit {
                target,
                edit: orphan.edit,
                original_unavailable,
            }),
        }));
    }
    Ok(None)
}

/// The preview the room's stored events give.
pub(crate) fn choose(
    tx: &ReadTx<'_>,
    room: &StoredRoom,
    rules: &RoomRules,
    account: &AccountView,
) -> Result<PreviewChoice, StoreError> {
    let room_id = room.room_id.as_ref();
    if room.membership == MembershipState::Invite {
        return Ok(PreviewChoice {
            source: Some(invite_source(tx, room, account)?),
            status: PreviewStatus::Known,
        });
    }
    let mut scan = Scan::default();
    let walked = walk_newest_first(tx, room_id, |event| {
        Ok(match scan.visit(tx, event, rules, account)? {
            Some(source) => ControlFlow::Break(source),
            None => ControlFlow::Continue(()),
        })
    })?;
    let history_missing = match walked {
        Walked::Stopped { stopped, .. } => {
            return Ok(PreviewChoice {
                source: Some(stopped),
                status: PreviewStatus::Known,
            });
        }
        Walked::Finished { history_missing } => history_missing,
    };
    if let Some(choice) = resolve_orphans(tx, room, &mut scan, history_missing, rules, account)? {
        return Ok(choice);
    }
    if !history_missing {
        let known_empty = tx.last_chunk(room_id)?.is_some();
        return Ok(PreviewChoice {
            source: None,
            status: if known_empty {
                PreviewStatus::Known
            } else {
                PreviewStatus::Unset
            },
        });
    }
    Ok(PreviewChoice {
        source: kept_source(tx, room, &scan, account)?,
        status: PreviewStatus::NeedsBackfill,
    })
}

/// What the room showed stays until its history finds a message or proves
/// there is none, or the row would go blank and sink for the length of the
/// walk. A redaction and an ignored sender already say it is gone for good.
fn kept_source(
    tx: &ReadTx<'_>,
    room: &StoredRoom,
    scan: &Scan,
    account: &AccountView,
) -> Result<Option<PreviewSource>, StoreError> {
    let source = PreviewSource::of(room);
    let Some(PreviewSource::Message { event_id, .. } | PreviewSource::State { event_id }) = &source
    else {
        return Ok(None);
    };
    let Some(event) = tx.event(&room.room_id, event_id)? else {
        return Ok(None);
    };
    let is_gone = event.redacted
        || scan.redacted.contains(event_id)
        || account.ignored.contains(&event.sender);
    Ok(if is_gone { None } else { source })
}

/// The original the room's preview is waiting for, unless the server already
/// said it does not have it.
pub(crate) fn awaited_original(room: &StoredRoom) -> Option<OwnedEventId> {
    match PreviewSource::of(room)? {
        PreviewSource::UnresolvedEdit {
            target,
            original_unavailable: false,
            ..
        } => Some(target),
        _ => None,
    }
}

/// Keeps a room from asking for an original the server does not have again.
pub(crate) fn note_original_unavailable(
    tx: &mut ReplayableTx<'_>,
    room_id: &RoomId,
) -> Result<(), StoreError> {
    let Some(mut room) = tx.room(room_id)? else {
        return Ok(());
    };
    if let Some(PreviewSource::UnresolvedEdit { target, edit, .. }) = PreviewSource::of(&room) {
        let source = PreviewSource::UnresolvedEdit {
            target,
            edit,
            original_unavailable: true,
        };
        room.preview = Some(encoded(&source)?);
        tx.put_room(&room)?;
    }
    Ok(())
}

fn own_stripped_member(
    tx: &ReadTx<'_>,
    room_id: &RoomId,
    own_user: &UserId,
) -> Result<Option<meteor_store::StrippedStateRow>, StoreError> {
    Ok(tx.stripped_state(room_id)?.into_iter().find(|row| {
        row.event_type == StateEventType::RoomMember && row.state_key == own_user.as_str()
    }))
}

/// The own stripped member event is an invite's only trace of who sent it.
/// Stripped state has no timestamp by the spec, yet servers send one along,
/// and with it a fresh login does not make every invite look new.
fn invite_source(
    tx: &ReadTx<'_>,
    room: &StoredRoom,
    account: &AccountView,
) -> Result<PreviewSource, StoreError> {
    let member = own_stripped_member(tx, &room.room_id, &account.user_id)?;
    let inviter = member
        .as_ref()
        .and_then(|row| row.raw.get_field("sender").ok().flatten());
    let at = member
        .as_ref()
        .and_then(|row| row.raw.get_field("origin_server_ts").ok().flatten())
        .or(room.invite_seen_at)
        .unwrap_or(MilliSecondsSinceUnixEpoch(ruma::uint!(0)));
    Ok(PreviewSource::Invite { inviter, at })
}

/// The inviter of a pending invite, with their display name and avatar as
/// the invite's stripped state tells them.
pub(crate) fn inviter_of(
    tx: &ReadTx<'_>,
    room_id: &RoomId,
    own_user: &UserId,
) -> Result<Option<(OwnedUserId, Option<RoomMemberEventContent>)>, StoreError> {
    let Some(member) = own_stripped_member(tx, room_id, own_user)? else {
        return Ok(None);
    };
    let Some(inviter) = member.raw.get_field::<OwnedUserId>("sender").ok().flatten() else {
        return Ok(None);
    };
    let stripped = tx.stripped_state(room_id)?;
    let profile = stripped
        .iter()
        .find(|row| {
            row.event_type == StateEventType::RoomMember && row.state_key == inviter.as_str()
        })
        .and_then(|row| {
            row.raw
                .get_field::<RoomMemberEventContent>("content")
                .ok()
                .flatten()
        });
    Ok(Some((inviter, profile)))
}

/// The display name of a user in the room, else the user ID, and their avatar.
fn sender_identity(member: Option<&MemberRow>, user_id: &UserId) -> (String, Option<String>) {
    (
        member
            .and_then(|member| member.display_name.clone())
            .unwrap_or_else(|| user_id.to_string()),
        member
            .and_then(|member| member.avatar.as_ref())
            .map(ToString::to_string),
    )
}

/// What the row shows as the room's latest message.
pub(crate) fn brief(
    tx: &ReadTx<'_>,
    room: &StoredRoom,
    rules: &RoomRules,
    push: &RoomPush<'_>,
    account: &AccountView,
) -> Result<Option<RoomMessageBriefData>, StoreError> {
    if let Some(since) = tx.oldest_unsent_message(&room.room_id)? {
        return sending_brief(tx, room, since, account).map(Some);
    }
    let Some(source) = PreviewSource::of(room) else {
        return Ok(None);
    };
    let room_id = room.room_id.as_ref();
    match source {
        PreviewSource::Invite { inviter, at } => Ok(Some(invite_brief(inviter.as_deref(), at))),
        PreviewSource::Message { event_id, edit } => {
            let Some(event) = tx.event(room_id, &event_id)? else {
                return Ok(None);
            };
            let edit = match edit {
                Some(edit) => tx.event(room_id, &edit)?,
                None => None,
            };
            let brief = event_brief(tx, &event, edit.as_ref(), rules, push, account)?;
            brief_or_kept(tx, room, &event, brief, push, account)
        }
        PreviewSource::State { event_id } => {
            let Some(event) = tx.event(room_id, &event_id)? else {
                return Ok(None);
            };
            let brief = event_brief(tx, &event, None, rules, push, account)?;
            brief_or_kept(tx, room, &event, brief, push, account)
        }
        PreviewSource::UnresolvedEdit { target, edit, .. } => {
            let Some(edit) = tx.event(room_id, &edit)? else {
                return Ok(None);
            };
            let mut brief = identified_brief(
                tx,
                &edit,
                effective_raw(&edit),
                MessagePreviewData::Message,
                false,
                push,
                account,
            )?;
            brief.event_id = Some(target.to_string());
            brief.is_replacement = true;
            Ok(Some(brief))
        }
    }
}

/// An event kept for a room's walk through history may no longer read as a
/// preview, as a key may just have shown it to be no message. It holds the
/// row's place with what it showed until then.
fn brief_or_kept(
    tx: &ReadTx<'_>,
    room: &StoredRoom,
    event: &StoredEvent,
    brief: Option<RoomMessageBriefData>,
    push: &RoomPush<'_>,
    account: &AccountView,
) -> Result<Option<RoomMessageBriefData>, StoreError> {
    if brief.is_some() || room.preview_status != PreviewStatus::NeedsBackfill {
        return Ok(brief);
    }
    let preview = if event.event_type == TimelineEventType::RoomEncrypted {
        MessagePreviewData::UnableToDecrypt
    } else {
        MessagePreviewData::Message
    };
    identified_brief(
        tx,
        event,
        effective_raw(event),
        preview,
        false,
        push,
        account,
    )
    .map(Some)
}

fn event_brief(
    tx: &ReadTx<'_>,
    event: &StoredEvent,
    edit: Option<&StoredEvent>,
    rules: &RoomRules,
    push: &RoomPush<'_>,
    account: &AccountView,
) -> Result<Option<RoomMessageBriefData>, StoreError> {
    if is_undecrypted(event) {
        return identified_brief(
            tx,
            event,
            effective_raw(event),
            MessagePreviewData::UnableToDecrypt,
            false,
            push,
            account,
        )
        .map(Some);
    }
    let (preview, is_system) = match rules.preview(event, edit) {
        None => return Ok(None),
        Some(RenderedPreview::Message(preview)) => (preview, false),
        Some(RenderedPreview::RoomEvent(draft)) => {
            let member = tx.member(&event.room_id, &event.sender)?;
            let (sender_name, _) = sender_identity(member.as_ref(), &event.sender);
            let event =
                draft.into_data(event.sender.as_str(), sender_name, account.user_id.as_str());
            (MessagePreviewData::RoomEvent { event }, true)
        }
    };
    // A mention is judged by what the message says now, which an edit may have
    // added or taken out. Counting notifications goes by the events instead.
    let current =
        edit.and_then(|edit| current_event(effective_raw(event), Some(effective_raw(edit))));
    let shown = current.as_ref().unwrap_or_else(|| effective_raw(event));
    let mut brief = identified_brief(tx, event, shown, preview, is_system, push, account)?;
    if matches!(brief.preview, MessagePreviewData::Call { .. }) {
        brief.ringing = ringing_kind(tx, &event.room_id, &account.user_id, shown, now())?;
    }
    Ok(Some(brief))
}

fn identified_brief(
    tx: &ReadTx<'_>,
    event: &StoredEvent,
    shown: &Raw<AnySyncTimelineEvent>,
    preview: MessagePreviewData,
    is_system: bool,
    push: &RoomPush<'_>,
    account: &AccountView,
) -> Result<RoomMessageBriefData, StoreError> {
    let member = tx.member(&event.room_id, &event.sender)?;
    let (sender_name, sender_avatar_url) = sender_identity(member.as_ref(), &event.sender);
    Ok(RoomMessageBriefData {
        event_id: Some(event.event_id.to_string()),
        preview,
        timestamp_millis: i64::from(event.ts.get()),
        sender_id: event.sender.to_string(),
        sender_name,
        sender_avatar_url,
        is_own_message: event.sender == account.user_id,
        is_system,
        is_mention: push.verdict(shown).highlights,
        is_replacement: false,
        awaits_key: false,
        ringing: None,
    })
}

/// Dart words an invite from `preview` and `is_system`, so an invite whose
/// inviter is unknown has no sender at all rather than a made-up one.
fn invite_brief(inviter: Option<&UserId>, at: MilliSecondsSinceUnixEpoch) -> RoomMessageBriefData {
    let sender_id = inviter.map(UserId::to_string).unwrap_or_default();
    RoomMessageBriefData {
        event_id: None,
        preview: MessagePreviewData::Invitation,
        timestamp_millis: i64::from(at.get()),
        sender_id: sender_id.clone(),
        sender_name: sender_id,
        sender_avatar_url: None,
        is_own_message: false,
        is_system: true,
        is_mention: false,
        is_replacement: false,
        awaits_key: false,
        ringing: None,
    }
}

fn sending_brief(
    tx: &ReadTx<'_>,
    room: &StoredRoom,
    since: MilliSecondsSinceUnixEpoch,
    account: &AccountView,
) -> Result<RoomMessageBriefData, StoreError> {
    let member = tx.member(&room.room_id, &account.user_id)?;
    let (sender_name, sender_avatar_url) = sender_identity(member.as_ref(), &account.user_id);
    Ok(RoomMessageBriefData {
        event_id: None,
        preview: MessagePreviewData::Sending,
        timestamp_millis: i64::from(since.get()),
        sender_id: account.user_id.to_string(),
        sender_name,
        sender_avatar_url,
        is_own_message: true,
        is_system: false,
        is_mention: false,
        is_replacement: false,
        awaits_key: false,
        ringing: None,
    })
}
