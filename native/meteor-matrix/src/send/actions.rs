//! What the user can do to send something: each action finds out what it needs
//! to know, and queues the rows for it.

use super::{
    content::{
        OutgoingText, Placement, PollDraft, RepliedTo, edited_message, edited_poll,
        message_content, new_poll, placed_message, poll_end, poll_vote, reaction, thread_relation,
    },
    echo::{LocalEcho, SendUpdate},
    events::{KnownEvent, hub_failure, known_event, latest_content},
    pipeline::RoomMessages,
    queue::{Drawn, NewRow, SendOutcome},
    request::{QueuedRequest, Target},
};
use meteor_dto::{
    ErrorCode, ForwardMessagesResultData, ForwardTargetResultData, HubError, ImagePackImageData,
    MessagePreviewData, PollEditOutcome, ThreadEventPreviewData,
};
use meteor_rules::{
    content::{
        MediaPreviewHints, message_type_is_forwardable, message_type_supports_edit,
        room_preview_from_msgtype,
    },
    names::name_without_profile,
    polls::{
        PollEdit, PollRelations, PollResponse, choice_after_tapping, may_end_poll, resolve_poll,
    },
    reactions::{is_image_reaction_key, wire_shortcode},
    spoilers::{MSC4193_SPOILER_KEY, MSC4193_SPOILER_REASON_KEY, media_spoiler_from_content},
};
use meteor_store::{ReadTx, SendKind, SendRow, StoreError};
use meteor_timeline::{
    aggregator::LocalAggregation,
    event::read_event,
    item::{ItemId, LocalSendState},
};
use ruma::{
    EventId, OwnedEventId, OwnedMxcUri, OwnedRoomId, OwnedTransactionId, RoomId, TransactionId,
    UInt,
    api::client::room::report_content,
    events::{
        AnySyncMessageLikeEvent, AnySyncTimelineEvent, Mentions, SyncMessageLikeEvent,
        poll::unstable_start::{UnstablePollStartContentBlock, UnstablePollStartEventContent},
        relation::RelationType,
        room::{
            ImageInfo,
            member::MembershipState,
            message::{MessageType, RoomMessageEventContent},
        },
        sticker::{StickerEventContent, StickerMediaSource},
    },
};
use serde::Serialize;
use serde_json::{Value, json};
use tokio::sync::broadcast;

const MESSAGE: &str = "m.room.message";
const REDACTION: &str = "m.room.redaction";
const REACTION: &str = "m.reaction";
const STICKER: &str = "m.sticker";
const POLL_START: &str = "org.matrix.msc3381.poll.start";
pub(super) const POLL_RESPONSE: &str = "org.matrix.msc3381.poll.response";
pub(super) const POLL_END: &str = "org.matrix.msc3381.poll.end";

/// The timeline an action comes from.
#[derive(Clone, Debug)]
pub struct SendTarget {
    pub room_id: OwnedRoomId,
    pub thread_root: Option<OwnedEventId>,
}

impl SendTarget {
    pub fn room(room_id: OwnedRoomId) -> Self {
        Self {
            room_id,
            thread_root: None,
        }
    }
}

/// What a queued row of the room says about a reaction.
struct ReactionRow {
    row: SendRow,
    sent_as: Option<OwnedEventId>,
}

/// What toggling finds.
enum OwnReaction {
    None,
    /// It is in the queue yet.
    Queued(OwnedTransactionId),
    /// It is on the server, as this event.
    Sent(OwnedEventId),
    /// The redaction of a reaction is in the queue yet.
    BeingRemoved(OwnedTransactionId),
}

fn preview_of(event: &KnownEvent) -> MessagePreviewData {
    if event.event_type == "m.room.encrypted" {
        return MessagePreviewData::UnableToDecrypt;
    }
    let Ok(AnySyncTimelineEvent::MessageLike(AnySyncMessageLikeEvent::RoomMessage(
        SyncMessageLikeEvent::Original(message),
    ))) = read_event(&event.raw)
    else {
        return MessagePreviewData::Message;
    };
    let hints = MediaPreviewHints::for_event(&event.raw, None);
    room_preview_from_msgtype(&message.content.msgtype, false, &hints)
}

pub(super) fn encoded<T: Serialize>(content: &T) -> Result<Value, HubError> {
    serde_json::to_value(content).map_err(|error| HubError::invalid(error.to_string()))
}

fn queued_requests(
    tx: &ReadTx<'_>,
    room_id: &RoomId,
) -> Result<Vec<(SendRow, QueuedRequest)>, StoreError> {
    let rows = tx.room_sends(room_id)?.into_iter();
    Ok(rows
        .filter_map(|row| Some((row.clone(), QueuedRequest::of(&row).ok()?)))
        .collect())
}

fn is_reaction_to(content: &Value, target: &EventId, key: &str) -> bool {
    let relation = &content["m.relates_to"];
    relation["event_id"].as_str() == Some(target.as_str()) && relation["key"].as_str() == Some(key)
}

fn reaction_request(event_id: &EventId, key: &str, shortcode: Option<&str>) -> QueuedRequest {
    let shortcode = shortcode
        .filter(|_| is_image_reaction_key(key))
        .and_then(wire_shortcode);
    let content = reaction(event_id, key, shortcode.as_deref());
    QueuedRequest::new(REACTION, content).acting_on(Target::Event(event_id.to_owned()))
}

/// The latest row of the user's reaction: one taken off and put back again
/// has several.
fn own_reaction_row(
    requests: &[(SendRow, QueuedRequest)],
    target: &EventId,
    key: &str,
) -> Option<ReactionRow> {
    requests.iter().rev().find_map(|(row, request)| {
        let is_it = row.kind == SendKind::Reaction && is_reaction_to(&request.content, target, key);
        is_it.then(|| ReactionRow {
            row: row.clone(),
            sent_as: request.sent_as.clone(),
        })
    })
}

fn own_reaction(
    tx: &ReadTx<'_>,
    room_id: &RoomId,
    own_user_id: &ruma::UserId,
    target: &EventId,
    key: &str,
) -> Result<OwnReaction, StoreError> {
    // One taken back on its way counts too: its redaction is yet to come.
    let requests = queued_requests(tx, room_id)?;
    let removal = |event_id: &EventId| {
        requests.iter().find_map(|(row, request)| {
            let removes = row.kind == SendKind::Redaction
                && request.target_event().map(AsRef::as_ref) == Some(event_id);
            removes.then_some(row)
        })
    };
    let sent = match own_reaction_row(&requests, target, key) {
        Some(ReactionRow {
            sent_as: Some(event_id),
            ..
        }) => Some(event_id),
        Some(ReactionRow { row, .. }) => {
            let pending = Target::Pending(row.txn_id.clone());
            let removal = requests.iter().find(|(row, request)| {
                row.kind == SendKind::Redaction && request.target.as_ref() == Some(&pending)
            });
            return Ok(match removal {
                Some((redaction, _)) => OwnReaction::BeingRemoved(redaction.txn_id.clone()),
                None => OwnReaction::Queued(row.txn_id),
            });
        }
        None => {
            let annotations =
                tx.related_events(room_id, target, Some(&RelationType::Annotation))?;
            let own = annotations
                .iter()
                .filter(|event| !event.redacted)
                .find(|event| {
                    event.sender == own_user_id
                        && KnownEvent::of_stored(event)
                            .is_some_and(|event| is_reaction_to(&event.content, target, key))
                });
            own.map(|event| event.event_id.clone())
        }
    };
    Ok(match sent {
        Some(event_id) => match removal(&event_id) {
            Some(redaction) => OwnReaction::BeingRemoved(redaction.txn_id.clone()),
            None => OwnReaction::Sent(event_id),
        },
        None => OwnReaction::None,
    })
}

/// A poll that an edit could still change. Only the event's own rules and
/// those of the room decide, as for the timeline.
fn poll_relations(
    tx: &ReadTx<'_>,
    room_id: &RoomId,
    poll: &KnownEvent,
) -> Result<PollRelations, StoreError> {
    let mut relations = PollRelations::default();
    let power_levels = crate::rooms::power_levels(tx, room_id)?;
    let related = tx.related_events(room_id, &poll.event_id, None)?;
    let readable = related.iter().filter(|event| !event.redacted);
    for event in readable.filter_map(KnownEvent::of_stored) {
        let Ok(AnySyncTimelineEvent::MessageLike(message)) = read_event(&event.raw) else {
            continue;
        };
        match message {
            AnySyncMessageLikeEvent::UnstablePollStart(SyncMessageLikeEvent::Original(edit)) => {
                let is_valid =
                    meteor_rules::edits::check_replacement(poll.edit_event(), event.edit_event())
                        .is_ok();
                if let (UnstablePollStartEventContent::Replacement(replacement), true) =
                    (edit.content, is_valid)
                {
                    relations.edits.push(PollEdit {
                        timestamp: edit.origin_server_ts,
                        poll: replacement.relates_to.new_content.poll_start,
                    });
                }
            }
            AnySyncMessageLikeEvent::UnstablePollResponse(SyncMessageLikeEvent::Original(
                response,
            )) => relations.responses.push(PollResponse {
                sender: response.sender,
                timestamp: response.origin_server_ts,
                answers: response.content.poll_response.answers,
            }),
            AnySyncMessageLikeEvent::UnstablePollEnd(SyncMessageLikeEvent::Original(end))
                if may_end_poll(&end.sender, &poll.sender, Some(&power_levels)) =>
            {
                relations.end_times.push(end.origin_server_ts);
            }
            _ => {}
        }
    }
    relations
        .responses
        .sort_by_key(|response| response.timestamp);
    Ok(relations)
}

/// The votes and ends of `poll` in the queue, oldest first, without those
/// taken back.
fn queued_on_poll(rows: &[SendRow], poll: &EventId) -> impl Iterator<Item = LocalEcho> {
    let poll = ItemId::Event(poll.to_owned());
    rows.iter().filter_map(LocalEcho::of).filter(move |echo| {
        echo.kind == SendKind::PollResponse && echo.target.as_ref() == Some(&poll)
    })
}

fn is_failed(echo: &LocalEcho) -> bool {
    matches!(echo.state, LocalSendState::Failed(_))
}

/// The event as a new one: the latest edit, without reply or thread relations
/// or mentions, so the copy stands on its own and does not ping anyone again.
/// Media keep their (possibly encrypted) source, so nothing is uploaded again.
/// Typed content would drop the unknown spoiler keys, so those carry over.
fn forwarded(event: &KnownEvent, latest: Value) -> Option<(String, Value)> {
    if event.redacted {
        return None;
    }
    let content = match event.event_type.as_str() {
        MESSAGE => {
            let msgtype: MessageType = serde_json::from_value(latest.clone()).ok()?;
            if !message_type_is_forwardable(&msgtype) {
                return None;
            }
            let is_media = matches!(msgtype, MessageType::Image(_) | MessageType::Video(_));
            let message = RoomMessageEventContent::new(msgtype).add_mentions(Mentions::new());
            let mut content = serde_json::to_value(message).ok()?;
            if is_media && let Some(spoiler) = media_spoiler_from_content(&latest) {
                content[MSC4193_SPOILER_KEY] = true.into();
                if let Some(reason) = spoiler.reason {
                    content[MSC4193_SPOILER_REASON_KEY] = reason.into();
                }
            }
            content
        }
        STICKER | POLL_START => {
            let mut content = latest;
            let fields = content.as_object_mut()?;
            fields.remove("m.relates_to");
            fields.remove("m.mentions");
            content
        }
        _ => return None,
    };
    Some((event.event_type.clone(), content))
}

/// Packs need not describe their images, and a sticker whose type stays
/// unknown is still worth sending.
fn sticker_content(image: &ImagePackImageData) -> Result<Value, HubError> {
    let url = OwnedMxcUri::from(image.url.clone());
    if !url.is_valid() {
        return Err(HubError::invalid("Invalid sticker URL"));
    }
    let mut info = ImageInfo::new();
    info.width = image.width.map(UInt::from);
    info.height = image.height.map(UInt::from);
    info.mimetype = image.mime_type.clone();
    info.size = image.size.and_then(UInt::new);
    let body = image
        .body
        .as_deref()
        .map(str::trim)
        .filter(|body| !body.is_empty());
    let body = body.unwrap_or(&image.shortcode).to_owned();
    encoded(&StickerEventContent::with_source(
        body,
        info,
        StickerMediaSource::Plain(url),
    ))
}

impl RoomMessages {
    pub(super) async fn ensure_joined(&self, room_id: &RoomId) -> Result<(), HubError> {
        let rooms = &self.session().rooms;
        match rooms
            .membership(room_id.to_owned())
            .await
            .map_err(hub_failure)?
        {
            Some(MembershipState::Join) => Ok(()),
            Some(_) => Err(HubError::new(
                ErrorCode::Forbidden,
                format!("Not joined to room {room_id}"),
            )),
            None => Err(HubError::not_found(format!("Room {room_id} is not known"))),
        }
    }

    async fn enqueue(
        &self,
        room_id: &RoomId,
        kind: SendKind,
        request: QueuedRequest,
    ) -> Result<OwnedTransactionId, HubError> {
        self.queue()
            .enqueue(room_id, NewRow::new(kind, request))
            .await
            .map_err(hub_failure)
    }

    async fn event(&self, room_id: &RoomId, event_id: &EventId) -> Result<KnownEvent, HubError> {
        known_event(self.session(), self.queue(), room_id, event_id).await
    }

    async fn replied_to(
        &self,
        room_id: &RoomId,
        event_id: &EventId,
    ) -> Result<RepliedTo, HubError> {
        let event = self.event(room_id, event_id).await?;
        Ok(RepliedTo {
            thread_root: event.thread_root(),
            event_id: event.event_id,
            sender: event.sender,
        })
    }

    /// The last event of a thread that isn't gone, which is what clients
    /// without threads show the next one as a reply to.
    async fn latest_of_thread(
        &self,
        room_id: &RoomId,
        root: &EventId,
    ) -> Result<RepliedTo, HubError> {
        let (read_room, read_root) = (room_id.to_owned(), root.to_owned());
        let latest = self
            .session()
            .store
            .read(move |tx| {
                let mut events = tx.thread_events(&read_room, &read_root)?;
                events.retain(|event| !event.redacted);
                Ok(events.into_iter().max_by_key(|event| event.ts))
            })
            .await
            .map_err(hub_failure)?;
        match latest {
            Some(event) => Ok(RepliedTo {
                event_id: event.event_id,
                sender: event.sender,
                thread_root: Some(root.to_owned()),
            }),
            None => self.replied_to(room_id, root).await,
        }
    }

    pub(super) async fn placement(
        &self,
        target: &SendTarget,
        reply_to: Option<&EventId>,
    ) -> Result<Placement, HubError> {
        let room_id = &target.room_id;
        let replied = match reply_to {
            Some(event_id) => Some(self.replied_to(room_id, event_id).await?),
            None => None,
        };
        Ok(match &target.thread_root {
            None => Placement::Room { reply_to: replied },
            Some(root) => Placement::Thread {
                root: root.clone(),
                latest: self.latest_of_thread(room_id, root).await?,
                reply_to: replied,
            },
        })
    }

    /// What a poll or sticker sent from a thread has to say about it.
    async fn add_thread_relation(
        &self,
        target: &SendTarget,
        content: &mut Value,
    ) -> Result<(), HubError> {
        if let Some(root) = &target.thread_root {
            let latest = self.latest_of_thread(&target.room_id, root).await?;
            content["m.relates_to"] = thread_relation(root, &latest.event_id);
        }
        Ok(())
    }

    /// Queues a message, and is done once it is safe on disk.
    /// Has sync bring the whole of what happens in the room: at one event a
    /// batch, what follows a message right away hides it from the room list.
    pub fn follow_room(&self, target: &SendTarget) {
        self.session().sync.open_room(&target.room_id);
    }

    pub async fn send_text(
        &self,
        target: &SendTarget,
        text: OutgoingText,
        reply_to: Option<&EventId>,
    ) -> Result<OwnedTransactionId, HubError> {
        self.ensure_joined(&target.room_id).await?;
        let placement = self.placement(target, reply_to).await?;
        let own_user_id = self.queue().own_user_id();
        let content = placed_message(message_content(text), own_user_id, placement);
        let request = QueuedRequest::new(MESSAGE, encoded(&content)?);
        self.enqueue(&target.room_id, SendKind::Message, request)
            .await
    }

    /// Queues a message under an id that stays the same however often this is
    /// done for it, as what asks may not get to hear that it went through.
    pub(crate) async fn send_text_as(
        &self,
        target: &SendTarget,
        text: OutgoingText,
        txn_id: OwnedTransactionId,
    ) -> Result<(), HubError> {
        self.ensure_joined(&target.room_id).await?;
        let placement = self.placement(target, None).await?;
        let own_user_id = self.queue().own_user_id();
        let content = placed_message(message_content(text), own_user_id, placement);
        let request = QueuedRequest::new(MESSAGE, encoded(&content)?);
        let new = NewRow::new(SendKind::Message, request);
        self.queue()
            .enqueue_as(&target.room_id, new, txn_id)
            .await
            .map(|_| ())
            .map_err(hub_failure)
    }

    /// Queues a message and waits for what becomes of it, however long the
    /// server stays away.
    pub async fn send_text_and_wait(
        &self,
        target: &SendTarget,
        text: OutgoingText,
        reply_to: Option<&EventId>,
    ) -> Result<SendOutcome, HubError> {
        let mut updates = self.send_updates();
        let txn_id = self.send_text(target, text, reply_to).await?;
        loop {
            match self.outcome_of(&mut updates, &txn_id).await? {
                SendOutcome::Waiting => {}
                outcome => return Ok(outcome),
            }
        }
    }

    /// To be asked before the message can have gone anywhere, for
    /// [`Self::outcome_of`].
    pub(crate) fn send_updates(&self) -> broadcast::Receiver<SendUpdate> {
        self.queue().subscribe()
    }

    pub(crate) async fn is_queued(&self, txn_id: &TransactionId) -> Result<bool, HubError> {
        self.queue().is_queued(txn_id).await.map_err(hub_failure)
    }

    /// What became of a queued message, or that it waits for the server.
    pub(crate) async fn outcome_of(
        &self,
        updates: &mut broadcast::Receiver<SendUpdate>,
        txn_id: &TransactionId,
    ) -> Result<SendOutcome, HubError> {
        let outcome = self.queue().outcome(updates, txn_id).await;
        outcome.map_err(hub_failure)
    }

    /// One line about an event loaded outside a timeline, for what a draft
    /// replies to or edits. `None` if it can't be had.
    pub async fn event_preview(
        &self,
        room_id: &RoomId,
        event_id: &EventId,
    ) -> Result<Option<ThreadEventPreviewData>, HubError> {
        let Ok(event) = self.event(room_id, event_id).await else {
            return Ok(None);
        };
        let (read_room, sender) = (room_id.to_owned(), event.sender.clone());
        let member = self
            .session()
            .store
            .read(move |tx| tx.member(&read_room, &sender))
            .await
            .map_err(hub_failure)?;
        let (sender_name, sender_avatar_url) = member.map_or((None, None), |member| {
            (
                member.display_name,
                member.avatar.map(|url| url.to_string()),
            )
        });
        Ok(Some(ThreadEventPreviewData {
            event_id: Some(event.event_id.to_string()),
            sender_id: event.sender.to_string(),
            sender_name: sender_name.unwrap_or_else(|| name_without_profile(&event.sender)),
            sender_avatar_url,
            preview: preview_of(&event),
            timestamp_millis: event.timestamp.get().into(),
        }))
    }

    pub async fn send_sticker(
        &self,
        target: &SendTarget,
        image: &ImagePackImageData,
        reply_to: Option<&EventId>,
    ) -> Result<(), HubError> {
        let mut content = sticker_content(image)?;
        self.ensure_joined(&target.room_id).await?;
        if image.mime_type.is_none() {
            let url = OwnedMxcUri::from(image.url.clone());
            let mime_type = self.session().media.cached_image_mime_type(url).await;
            if let Some(mime_type) = mime_type {
                content["info"]["mimetype"] = mime_type.into();
            }
        }
        match (reply_to, &target.thread_root) {
            (Some(reply_to), Some(root)) => {
                content["m.relates_to"] = json!({
                    "rel_type": "m.thread",
                    "event_id": root,
                    "is_falling_back": false,
                    "m.in_reply_to": { "event_id": reply_to },
                });
            }
            (Some(reply_to), None) => {
                content["m.relates_to"] = json!({ "m.in_reply_to": { "event_id": reply_to } });
            }
            (None, _) => self.add_thread_relation(target, &mut content).await?,
        }
        let request = QueuedRequest::new(STICKER, content);
        self.enqueue(&target.room_id, SendKind::Message, request)
            .await?;
        Ok(())
    }

    pub async fn edit_message(
        &self,
        target: &SendTarget,
        event_id: &EventId,
        text: OutgoingText,
    ) -> Result<(), HubError> {
        let room_id = &target.room_id;
        self.ensure_joined(room_id).await?;
        let event = self.event(room_id, event_id).await?;
        if event.sender != self.queue().own_user_id() {
            return Err(HubError::invalid("Only your own messages can be edited"));
        }
        if event.event_type != MESSAGE {
            return Err(HubError::invalid("Only messages can be edited"));
        }
        let original: RoomMessageEventContent = serde_json::from_value(event.content)
            .map_err(|_| HubError::invalid("Only messages can be edited"))?;
        if !message_type_supports_edit(&original.msgtype) {
            return Err(HubError::invalid("This message can't be edited"));
        }
        let OutgoingText {
            body,
            formatted_body,
            mentions,
            ..
        } = text;
        let edit = edited_message(event_id, original, body.trim(), formatted_body, &mentions)?;
        let request = QueuedRequest::new(MESSAGE, encoded(&edit)?)
            .acting_on(Target::Event(event_id.to_owned()));
        self.enqueue(room_id, SendKind::Edit, request).await?;
        Ok(())
    }

    /// Answers like the request it used to be: a redaction the server refuses
    /// comes back as an error and leaves nothing behind. One that can't get
    /// through for now stays queued.
    pub async fn delete_message(
        &self,
        target: &SendTarget,
        event_id: &EventId,
    ) -> Result<(), HubError> {
        let room_id = &target.room_id;
        self.ensure_joined(room_id).await?;
        let queue = self.queue();
        let mut updates = queue.subscribe();
        let request =
            QueuedRequest::new(REDACTION, json!({})).acting_on(Target::Event(event_id.to_owned()));
        let txn_id = self.enqueue(room_id, SendKind::Redaction, request).await?;
        let outcome = queue.outcome(&mut updates, &txn_id).await;
        if let SendOutcome::Failed(failure) = outcome.map_err(hub_failure)? {
            queue.discard(&txn_id).await.map_err(hub_failure)?;
            return Err(failure.to_hub("Failed to delete message"));
        }
        Ok(())
    }

    /// Sends a failed row again, and has everything waiting in the room try
    /// again now.
    pub async fn retry(&self, txn_id: &TransactionId) -> Result<(), HubError> {
        match self.queue().retry(txn_id).await.map_err(hub_failure)? {
            true => Ok(()),
            false => Err(HubError::not_found("Message is no longer pending")),
        }
    }

    /// Drops a local echo that has not reached the server, which is how the
    /// user unblocks the ones waiting behind it.
    pub async fn discard(&self, txn_id: &TransactionId) -> Result<(), HubError> {
        match self.queue().discard(txn_id).await.map_err(hub_failure)? {
            true => Ok(()),
            false => Err(HubError::not_found("Message is no longer pending")),
        }
    }

    pub async fn report_message(
        &self,
        room_id: &RoomId,
        event_id: &EventId,
        reason: Option<String>,
    ) -> Result<(), HubError> {
        let mut request = report_content::v3::Request::new(room_id.to_owned(), event_id.to_owned());
        request.reason = reason
            .map(|reason| reason.trim().to_owned())
            .filter(|reason| !reason.is_empty());
        self.session()
            .net
            .send(request)
            .await
            .map(|_| ())
            .map_err(|error| error.to_hub("Failed to report message"))
    }

    pub async fn send_poll(&self, target: &SendTarget, draft: PollDraft) -> Result<(), HubError> {
        self.ensure_joined(&target.room_id).await?;
        let mut content = encoded(&new_poll(draft)?)?;
        self.add_thread_relation(target, &mut content).await?;
        let request = QueuedRequest::new(POLL_START, content);
        self.enqueue(&target.room_id, SendKind::Message, request)
            .await?;
        Ok(())
    }

    pub async fn edit_poll(
        &self,
        target: &SendTarget,
        poll_event_id: &EventId,
        draft: PollDraft,
    ) -> Result<PollEditOutcome, HubError> {
        let room_id = &target.room_id;
        self.ensure_joined(room_id).await?;
        let (event, original) = self.poll(room_id, poll_event_id).await?;
        let read_room = room_id.clone();
        let relations = self
            .session()
            .store
            .read(move |tx| poll_relations(tx, &read_room, &event))
            .await
            .map_err(hub_failure)?;
        let poll = resolve_poll(&original, &relations);
        if poll.is_closed {
            return Ok(PollEditOutcome::Ended);
        }
        if poll.votes.values().any(|voters| !voters.is_empty()) {
            return Ok(PollEditOutcome::HasVotes);
        }
        let answers = poll.content.answers.into_iter();
        let answers = answers.map(|answer| (answer.id, answer.text)).collect();
        let edit = edited_poll(poll_event_id, answers, draft)?;
        let request = QueuedRequest::new(POLL_START, encoded(&edit)?)
            .acting_on(Target::Event(poll_event_id.to_owned()));
        self.enqueue(room_id, SendKind::Edit, request).await?;
        Ok(PollEditOutcome::Sent)
    }

    /// The poll `poll_event_id` as it was started.
    async fn poll(
        &self,
        room_id: &RoomId,
        poll_event_id: &EventId,
    ) -> Result<(KnownEvent, UnstablePollStartContentBlock), HubError> {
        let event = self.event(room_id, poll_event_id).await?;
        let Ok(AnySyncTimelineEvent::MessageLike(AnySyncMessageLikeEvent::UnstablePollStart(
            SyncMessageLikeEvent::Original(original),
        ))) = read_event(&event.raw)
        else {
            return Err(HubError::invalid("Not a poll"));
        };
        let UnstablePollStartEventContent::New(original) = original.content else {
            return Err(HubError::invalid("Not a poll"));
        };
        Ok((event, original.poll_start))
    }

    /// Ends a poll. A vote of it that failed goes, as it would come too late.
    pub async fn end_poll(
        &self,
        target: &SendTarget,
        poll_event_id: &EventId,
    ) -> Result<(), HubError> {
        self.ensure_joined(&target.room_id).await?;
        let content = encoded(&poll_end(poll_event_id.to_owned()))?;
        let request = QueuedRequest::new(POLL_END, content)
            .acting_on(Target::Event(poll_event_id.to_owned()));
        let poll = poll_event_id.to_owned();
        let drawn = self.queue().enqueue_drawn(&target.room_id, move |_, rows| {
            let failed = queued_on_poll(rows, &poll).filter(is_failed);
            Ok(Some(Drawn {
                row: NewRow::new(SendKind::PollResponse, request),
                moot: failed.map(|echo| echo.transaction_id).collect(),
            }))
        });
        drawn.await.map_err(hub_failure)?;
        Ok(())
    }

    /// Chooses `answer_id` of a poll, or takes it back. The whole choice that
    /// makes is drawn from the latest one this client queued, or else the
    /// latest one that came back, in the write that queues it, so taps in
    /// quick succession each build on the one before. A vote of the poll
    /// that failed goes, as the new one replaces it. `None` when the tap
    /// changes nothing, as the poll ended or the choice is full.
    pub async fn toggle_poll_answer(
        &self,
        target: &SendTarget,
        poll_event_id: &EventId,
        answer_id: String,
    ) -> Result<Option<OwnedTransactionId>, HubError> {
        let room_id = &target.room_id;
        self.ensure_joined(room_id).await?;
        let (event, original) = self.poll(room_id, poll_event_id).await?;
        let own_user_id = self.queue().own_user_id().to_owned();
        let (read_room, poll) = (room_id.clone(), poll_event_id.to_owned());
        let drawn = self.queue().enqueue_drawn(room_id, move |tx, rows| {
            let mut relations = poll_relations(tx, &read_room, &event)?;
            let mut moot = Vec::new();
            for echo in queued_on_poll(rows, &poll) {
                if is_failed(&echo) {
                    if echo.event_type == POLL_RESPONSE {
                        moot.push(echo.transaction_id);
                    }
                    continue;
                }
                match echo.aggregation() {
                    Some((_, LocalAggregation::PollEnd)) => relations.own_end_pending = true,
                    Some((_, LocalAggregation::PollResponse { answers, timestamp })) => {
                        relations.own_vote_pending = Some(PollResponse {
                            sender: own_user_id.clone(),
                            timestamp,
                            answers,
                        });
                    }
                    _ => {}
                }
            }
            let resolved = resolve_poll(&original, &relations);
            if resolved.is_closed {
                return Ok(None);
            }
            let Some(choice) = choice_after_tapping(&resolved, &own_user_id, &answer_id) else {
                return Ok(None);
            };
            let content = serde_json::to_value(poll_vote(poll.clone(), choice))
                .map_err(StoreError::undecodable)?;
            let request =
                QueuedRequest::new(POLL_RESPONSE, content).acting_on(Target::Event(poll.clone()));
            Ok(Some(Drawn {
                row: NewRow::new(SendKind::PollResponse, request),
                moot,
            }))
        });
        drawn.await.map_err(hub_failure)
    }

    /// `true` if the reaction is on now. `shortcode` goes along when adding an
    /// image reaction.
    pub async fn toggle_reaction(
        &self,
        target: &SendTarget,
        event_id: &EventId,
        key: &str,
        shortcode: Option<&str>,
    ) -> Result<bool, HubError> {
        let key = key.trim();
        if key.is_empty() {
            return Err(HubError::invalid("Reaction cannot be empty"));
        }
        let room_id = &target.room_id;
        self.ensure_joined(room_id).await?;
        let own_user_id = self.queue().own_user_id().to_owned();
        let (read_room, read_event, read_key) =
            (room_id.clone(), event_id.to_owned(), key.to_owned());
        let found = self
            .session()
            .store
            .read(move |tx| own_reaction(tx, &read_room, &own_user_id, &read_event, &read_key))
            .await
            .map_err(hub_failure)?;
        match found {
            OwnReaction::Queued(txn_id) => {
                self.discard(&txn_id).await?;
                Ok(false)
            }
            OwnReaction::BeingRemoved(redaction) => {
                let new = NewRow::new(
                    SendKind::Reaction,
                    reaction_request(event_id, key, shortcode),
                );
                let queue = self.queue();
                let taken_back = queue.take_back_removal(room_id, &redaction, new);
                taken_back.await.map_err(hub_failure)?;
                Ok(true)
            }
            OwnReaction::Sent(reaction_event) => {
                let request = QueuedRequest::new(REDACTION, json!({}))
                    .acting_on(Target::Event(reaction_event));
                self.enqueue(room_id, SendKind::Redaction, request).await?;
                Ok(false)
            }
            OwnReaction::None => {
                let request = reaction_request(event_id, key, shortcode);
                self.enqueue(room_id, SendKind::Reaction, request).await?;
                Ok(true)
            }
        }
    }

    /// Forwards events of one room to each target room, in chronological
    /// order. Targets are independent: a failure in one room is reported in its
    /// result and does not stop the others.
    pub async fn forward_messages(
        &self,
        source_room: &RoomId,
        source_event_ids: &[String],
        target_room_ids: &[String],
    ) -> Result<ForwardMessagesResultData, HubError> {
        let mut forwardable = Vec::with_capacity(source_event_ids.len());
        let mut skipped_event_ids = Vec::new();
        for source_event_id in source_event_ids {
            match self.forwarded_event(source_room, source_event_id).await {
                Some(entry) => forwardable.push(entry),
                None => skipped_event_ids.push(source_event_id.clone()),
            }
        }
        if forwardable.is_empty() {
            return Err(HubError::invalid(
                "None of the selected messages can be forwarded",
            ));
        }
        forwardable.sort_by_key(|(timestamp, _)| *timestamp);
        let mut targets = Vec::with_capacity(target_room_ids.len());
        for target_room_id in target_room_ids {
            let (forwarded_count, error) = self.forward_to(target_room_id, &forwardable).await;
            targets.push(ForwardTargetResultData {
                room_id: target_room_id.clone(),
                forwarded_count,
                error_code: error.as_ref().map(|error| error.code),
                error: error.map(|error| error.message),
            });
        }
        Ok(ForwardMessagesResultData {
            targets,
            skipped_event_ids,
        })
    }

    async fn forwarded_event(
        &self,
        room_id: &RoomId,
        event_id: &str,
    ) -> Option<(ruma::MilliSecondsSinceUnixEpoch, (String, Value))> {
        let event_id = EventId::parse(event_id).ok()?;
        let event = self.event(room_id, &event_id).await.ok()?;
        let timestamp = event.timestamp;
        let read_room = room_id.to_owned();
        let read_event = event.clone();
        let latest = self
            .session()
            .store
            .read(move |tx| latest_content(tx, &read_room, &read_event))
            .await
            .ok()?;
        Some((timestamp, forwarded(&event, latest)?))
    }

    async fn forward_to(
        &self,
        room_id: &str,
        contents: &[(ruma::MilliSecondsSinceUnixEpoch, (String, Value))],
    ) -> (u32, Option<HubError>) {
        let room_id = match RoomId::parse(room_id) {
            Ok(room_id) => room_id,
            Err(error) => {
                return (
                    0,
                    Some(HubError::invalid(format!("Invalid room id: {error}"))),
                );
            }
        };
        if let Err(error) = self.ensure_joined(&room_id).await {
            return (0, Some(error));
        }
        let mut forwarded_count = 0;
        for (_, (event_type, content)) in contents {
            let request = QueuedRequest::new(event_type.clone(), content.clone());
            if let Err(error) = self.enqueue(&room_id, SendKind::Message, request).await {
                return (forwarded_count, Some(error));
            }
            forwarded_count += 1;
        }
        (forwarded_count, None)
    }
}
