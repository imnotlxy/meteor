//! Text spoilers (`<span data-mx-spoiler>`) and MSC4193 media spoilers.
//!
//! Anything shown outside a rendered message bubble (room list previews,
//! notifications, reply previews, search) only has plain text and cannot hide
//! a spoiler, so it goes through [`spoiler_safe_body`], or previews read the
//! HTML's text through [`formatted_plain_text`]. Media spoilers are not
//! modelled by ruma, so their flags are read from the raw event JSON.

use crate::client::session::lifecycle::check_session;
use crate::client::session::registry::{Session, SessionGuard, SessionLocal};
use crate::client::text::trimmed_non_empty;
use crate::error::HubResult;
use matrix_sdk::{
    ruma::{
        OwnedRoomId, OwnedTransactionId, RoomId, TransactionId,
        html::{Html, NodeData, NodeRef},
        serde::Raw,
    },
    send_queue::{LocalEcho, LocalEchoContent, RoomSendQueueUpdate},
};
use serde_json::Value;
use std::{
    collections::HashMap,
    sync::{
        Arc,
        atomic::{AtomicU64, Ordering},
    },
};

/// Unstable MSC4193 keys, flat in the media event content.
pub(in crate::client) const MSC4193_SPOILER_KEY: &str = "page.codeberg.everypizza.msc4193.spoiler";
pub(in crate::client) const MSC4193_SPOILER_REASON_KEY: &str =
    "page.codeberg.everypizza.msc4193.spoiler.reason";
/// Stable MSC4193 form: `"m.spoiler": { "reason": "…" }`.
const STABLE_SPOILER_KEY: &str = "m.spoiler";

#[derive(Clone, Debug, Default, PartialEq)]
pub struct MediaSpoiler {
    pub reason: Option<String>,
}

/// A local echo has no event JSON to read the spoiler keys from, so spoiler
/// media sent from this client is remembered by its upload URI for as long as
/// a local echo can show it: until the remote echo replaces it, the send is
/// cancelled, or the event was sent and no timeline of its room that may show
/// its local echo is left, see [`LocalEchoLease`]. Logging out forgets them
/// all.
static PENDING_MEDIA_SPOILERS: SessionLocal<PendingMediaSpoilers> =
    SessionLocal::new(|| parking_lot::Mutex::new(HashMap::new()));
/// Process-wide: ids only need to be unique, and never repeat across sessions.
static NEXT_PENDING_MEDIA_SPOILER: AtomicU64 = AtomicU64::new(1);

type PendingMediaSpoilers = parking_lot::Mutex<HashMap<String, PendingMediaSpoiler>>;

struct PendingMediaSpoiler {
    /// Tells this entry apart from one remembered later for the same URI.
    id: u64,
    /// Only work of this session (sends, its send queue updates) touches it.
    session: u64,
    room_id: OwnedRoomId,
    spoiler: MediaSpoiler,
    /// The send queue accepted the event: from then on, its absence from the
    /// queue means it was sent or cancelled.
    enqueued: bool,
    /// Learnt from the send queue's local echo of the event.
    transaction_id: Option<OwnedTransactionId>,
    /// Sent, so only the local echoes already in timelines still show it.
    sent: bool,
}

fn pending_media_spoilers() -> SessionGuard<HashMap<String, PendingMediaSpoiler>> {
    PENDING_MEDIA_SPOILERS.current().lock_arc()
}

/// Called before the event is queued, so that its first local echo is
/// already masked. Fails once `session` has ended: checked under the lock
/// that logout clears the spoilers under after replacing the session, so a
/// send outliving its session leaves nothing behind. Returns the entry's id.
pub(in crate::client) fn remember_pending_media_spoiler(
    session: u64,
    room_id: OwnedRoomId,
    media_uri: String,
    spoiler: MediaSpoiler,
) -> HubResult<u64> {
    let mut pending = pending_media_spoilers();
    check_session(Some(session))?;
    let id = NEXT_PENDING_MEDIA_SPOILER.fetch_add(1, Ordering::Relaxed);
    pending.insert(
        media_uri,
        PendingMediaSpoiler {
            id,
            session,
            room_id,
            spoiler,
            enqueued: false,
            transaction_id: None,
            sent: false,
        },
    );
    Ok(id)
}

/// The send queue accepted the event of entry `id`.
pub(in crate::client) fn pending_media_spoiler_enqueued(media_uri: &str, id: u64) {
    if let Some(entry) = pending_media_spoilers().get_mut(media_uri)
        && entry.id == id
    {
        entry.enqueued = true;
    }
}

pub(in crate::client) fn pending_media_spoiler(media_uri: &str) -> Option<MediaSpoiler> {
    pending_media_spoilers()
        .get(media_uri)
        .map(|pending| pending.spoiler.clone())
}

pub(in crate::client) fn forget_pending_media_spoiler(media_uri: &str) {
    pending_media_spoilers().remove(media_uri);
}

/// Forgets entry `id` only, not one a later send remembered for the URI.
pub(in crate::client) fn forget_pending_media_spoiler_entry(media_uri: &str, id: u64) {
    let mut pending = pending_media_spoilers();
    if pending.get(media_uri).is_some_and(|entry| entry.id == id) {
        pending.remove(media_uri);
    }
}

pub(in crate::client) fn clear_pending_media_spoilers(ended: &Session) {
    PENDING_MEDIA_SPOILERS.of(ended).lock().clear();
}

/// How many timeline projections of each room may show local echoes.
static LOCAL_ECHO_HOLDERS: SessionLocal<LocalEchoHolders> =
    SessionLocal::new(|| parking_lot::Mutex::new(HashMap::new()));

type LocalEchoHolders = parking_lot::Mutex<HashMap<OwnedRoomId, usize>>;

fn local_echo_holders() -> SessionGuard<HashMap<OwnedRoomId, usize>> {
    LOCAL_ECHO_HOLDERS.current().lock_arc()
}

/// Held by a timeline from before the SDK builds it, which already loads the
/// queued local echoes, until it is dropped: whether it has published a
/// snapshot yet or not, it may project a local echo whose event was sent
/// meanwhile, and needs its spoiler for that. Keeps the state of the session
/// it was taken in, since a timeline can outlive that session's place in the
/// main slot and must not release a lease of the next account's.
pub(in crate::client) struct LocalEchoLease {
    room_id: OwnedRoomId,
    holders: Arc<LocalEchoHolders>,
    spoilers: Arc<PendingMediaSpoilers>,
}

impl LocalEchoLease {
    pub(in crate::client) fn acquire(room_id: &RoomId) -> Self {
        let holders = LOCAL_ECHO_HOLDERS.current();
        *holders.lock().entry(room_id.to_owned()).or_default() += 1;
        Self {
            room_id: room_id.to_owned(),
            holders,
            spoilers: PENDING_MEDIA_SPOILERS.current(),
        }
    }
}

impl Drop for LocalEchoLease {
    fn drop(&mut self) {
        {
            let mut holders = self.holders.lock();
            if let Some(count) = holders.get_mut(&self.room_id) {
                *count -= 1;
                if *count == 0 {
                    holders.remove(&self.room_id);
                }
            }
        }
        forget_sent_media_spoilers(&self.spoilers, |room_id| {
            self.holders.lock().contains_key(room_id)
        });
    }
}

/// Whether a timeline of the room holds a [`LocalEchoLease`].
pub(in crate::client) fn may_show_local_echoes(room_id: &RoomId) -> bool {
    local_echo_holders().contains_key(room_id)
}

/// Follows the events of `session` that carry a remembered spoiler through
/// its send queue. `has_timeline` tells whether a room may still show local
/// echoes, see [`may_show_local_echoes`].
pub(in crate::client) fn on_send_queue_update(
    session: u64,
    room_id: &RoomId,
    update: &RoomSendQueueUpdate,
    has_timeline: impl Fn(&RoomId) -> bool,
) {
    match update {
        RoomSendQueueUpdate::NewLocalEvent(LocalEcho {
            transaction_id,
            content: LocalEchoContent::Event {
                serialized_event, ..
            },
        }) => {
            if let Some(media_uri) = media_uri_of_content(serialized_event.raw().0) {
                media_spoiler_queued(session, room_id, &media_uri, transaction_id);
            }
        }
        RoomSendQueueUpdate::CancelledLocalEvent { transaction_id } => {
            media_spoiler_cancelled(session, transaction_id);
        }
        RoomSendQueueUpdate::SentEvent { transaction_id, .. } => {
            media_spoiler_sent(session, room_id, transaction_id, has_timeline);
        }
        _ => {}
    }
}

fn media_spoiler_queued(
    session: u64,
    room_id: &RoomId,
    media_uri: &str,
    transaction_id: &TransactionId,
) {
    if let Some(entry) = pending_media_spoilers().get_mut(media_uri)
        && entry.session == session
        && entry.room_id == room_id
    {
        entry.enqueued = true;
        entry.transaction_id = Some(transaction_id.to_owned());
    }
}

fn media_spoiler_cancelled(session: u64, transaction_id: &TransactionId) {
    pending_media_spoilers().retain(|_, entry| {
        entry.session != session || entry.transaction_id.as_deref() != Some(transaction_id)
    });
}

fn media_spoiler_sent(
    session: u64,
    room_id: &RoomId,
    transaction_id: &TransactionId,
    has_timeline: impl Fn(&RoomId) -> bool,
) {
    let mut pending = pending_media_spoilers();
    // Asked under the lock that [`forget_sent_media_spoilers`] takes once a
    // timeline is gone, so a timeline closing meanwhile cannot be missed.
    let shown = has_timeline(room_id);
    pending.retain(|_, entry| {
        if entry.session != session || entry.transaction_id.as_deref() != Some(transaction_id) {
            return true;
        }
        entry.sent = true;
        shown
    });
}

/// An entry known to be queued, sampled before the queue it is checked
/// against.
pub(in crate::client) struct QueuedMediaSpoiler {
    media_uri: String,
    id: u64,
}

/// For when updates of `session`'s send queue were missed: the entries of
/// each room whose event is known to be queued and not sent yet. Taken before
/// reading the queue, as only those can tell from their absence there that
/// they left it; one still being queued is not known to be queued yet.
pub(in crate::client) fn queued_media_spoilers(
    session: u64,
) -> HashMap<OwnedRoomId, Vec<QueuedMediaSpoiler>> {
    let mut rooms: HashMap<OwnedRoomId, Vec<QueuedMediaSpoiler>> = HashMap::new();
    for (media_uri, entry) in pending_media_spoilers().iter() {
        if entry.session != session || entry.sent || !entry.enqueued {
            continue;
        }
        rooms
            .entry(entry.room_id.clone())
            .or_default()
            .push(QueuedMediaSpoiler {
                media_uri: media_uri.clone(),
                id: entry.id,
            });
    }
    rooms
}

/// `sampled` were queued in `room_id` before `still_queued`, the media the
/// room's send queue holds now with their transaction IDs, was read: those
/// missing from it were sent or cancelled. Entries remembered again since
/// are left alone. The ones still queued learn their transaction ID, which
/// the missed updates may have carried.
pub(in crate::client) fn reconcile_pending_media_spoilers(
    room_id: &RoomId,
    sampled: &[QueuedMediaSpoiler],
    still_queued: &HashMap<String, OwnedTransactionId>,
    has_timeline: impl Fn(&RoomId) -> bool,
) {
    let mut pending = pending_media_spoilers();
    let shown = has_timeline(room_id);
    for queued in sampled {
        let Some(entry) = pending.get_mut(&queued.media_uri) else {
            continue;
        };
        if entry.id != queued.id {
            continue;
        }
        if let Some(transaction_id) = still_queued.get(&queued.media_uri) {
            entry.transaction_id = Some(transaction_id.clone());
            continue;
        }
        entry.sent = true;
        if !shown {
            pending.remove(&queued.media_uri);
        }
    }
}

/// Called once a timeline is gone: a sent event's local echo only lives in
/// the timelines that showed it while it was sent, and one built later
/// shows the remote event, which carries the spoiler itself.
fn forget_sent_media_spoilers(
    spoilers: &PendingMediaSpoilers,
    has_timeline: impl Fn(&RoomId) -> bool,
) {
    spoilers
        .lock()
        .retain(|_, entry| !entry.sent || has_timeline(&entry.room_id));
}

/// The upload URI in a media event's content, encrypted or not.
pub(in crate::client) fn media_uri_of_content<T>(content: &Raw<T>) -> Option<String> {
    let content: Value = serde_json::from_str(content.json().get()).ok()?;
    let uri = content
        .get("url")
        .or_else(|| content.get("file")?.get("url"))?;
    uri.as_str().map(str::to_owned)
}

pub(in crate::client) fn media_spoiler_from_event_json(event_json: &str) -> Option<MediaSpoiler> {
    let event: Value = serde_json::from_str(event_json).ok()?;
    media_spoiler_from_content(event.get("content")?)
}

pub(in crate::client) fn media_spoiler_from_content(content: &Value) -> Option<MediaSpoiler> {
    if content.get(MSC4193_SPOILER_KEY).and_then(Value::as_bool) == Some(true) {
        return Some(MediaSpoiler {
            reason: trimmed_non_empty(
                content
                    .get(MSC4193_SPOILER_REASON_KEY)
                    .and_then(Value::as_str),
            ),
        });
    }
    let stable = content.get(STABLE_SPOILER_KEY)?;
    if !stable.is_object() {
        return None;
    }
    Some(MediaSpoiler {
        reason: trimmed_non_empty(stable.get("reason").and_then(Value::as_str)),
    })
}

/// `[Spoiler]` / `[Spoiler for reason]`, the fallback the spec shows for
/// `body` (without the optional uploaded-text link).
pub(in crate::client) fn spoiler_fallback(reason: Option<&str>) -> String {
    match reason.map(str::trim).filter(|reason| !reason.is_empty()) {
        Some(reason) => format!("[Spoiler for {reason}]"),
        None => "[Spoiler]".to_owned(),
    }
}

/// The text `formatted_html` shows, without its reply fallback and with every
/// spoiler replaced by its fallback. Previews prefer it to `body`, which
/// clients fill with the Markdown source the HTML was rendered from.
pub(in crate::client) fn formatted_plain_text(formatted_html: &str) -> String {
    SpoilerSafeText::of_html(formatted_html)
        .output
        .trim()
        .to_owned()
}

/// Returns `body` unless it repeats text that `formatted_html` hides in a
/// spoiler; such non-compliant bodies are rebuilt from the HTML with every
/// spoiler replaced by its fallback.
pub(in crate::client) fn spoiler_safe_body(body: &str, formatted_html: Option<&str>) -> String {
    let Some(html) = formatted_html.filter(|html| html.contains("data-mx-spoiler")) else {
        return body.to_owned();
    };
    let text = SpoilerSafeText::of_html(html);
    let leaks_spoiler = text
        .spoiled_texts
        .iter()
        .map(|spoiled| spoiled.trim())
        .any(|spoiled| !spoiled.is_empty() && body.contains(spoiled));
    if !leaks_spoiler {
        return body.to_owned();
    }
    text.output.trim().to_owned()
}

#[derive(Default)]
struct SpoilerSafeText {
    output: String,
    spoiled_texts: Vec<String>,
}

impl SpoilerSafeText {
    fn of_html(html: &str) -> Self {
        let mut text = Self::default();
        for child in Html::parse(html).children() {
            text.visit(&child);
        }
        text
    }

    fn visit(&mut self, node: &NodeRef) {
        match node.data() {
            NodeData::Text(text) => self.output.push_str(&text.borrow()),
            NodeData::Element(element) => {
                let name = element.name.local.as_ref().to_ascii_lowercase();
                if name == "mx-reply" {
                    return;
                }
                let spoiler_reason = element
                    .attrs
                    .borrow()
                    .iter()
                    .find(|attribute| attribute.name.local.as_ref() == "data-mx-spoiler")
                    .map(|attribute| attribute.value.to_string());
                if let Some(reason) = spoiler_reason {
                    let mut spoiled = SpoilerSafeText::default();
                    for child in node.children() {
                        spoiled.visit(&child);
                    }
                    self.spoiled_texts.push(spoiled.output);
                    self.spoiled_texts.extend(spoiled.spoiled_texts);
                    self.output.push_str(&spoiler_fallback(Some(&reason)));
                    return;
                }
                let is_block = matches!(
                    name.as_str(),
                    "p" | "div"
                        | "blockquote"
                        | "pre"
                        | "li"
                        | "ul"
                        | "ol"
                        | "tr"
                        | "h1"
                        | "h2"
                        | "h3"
                        | "h4"
                        | "h5"
                        | "h6"
                );
                if name == "br" || is_block {
                    self.break_line();
                }
                for child in node.children() {
                    self.visit(&child);
                }
                if is_block {
                    self.break_line();
                }
            }
            NodeData::Document | NodeData::Other => {
                for child in node.children() {
                    self.visit(&child);
                }
            }
        }
    }

    fn break_line(&mut self) {
        if !self.output.is_empty() && !self.output.ends_with('\n') {
            self.output.push('\n');
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::client::session::lifecycle::{MAIN_SESSION_TESTS, replace_client_for_tests};
    use serde_json::json;

    #[tokio::test]
    async fn a_lease_outliving_its_session_leaves_the_next_sessions_lease_alone() {
        let _serial = MAIN_SESSION_TESTS.lock().await;
        let room_id = room("!a:localhost");
        let of_the_ended_session = LocalEchoLease::acquire(&room_id);
        replace_client_for_tests(None).await;
        let of_the_next_session = LocalEchoLease::acquire(&room_id);

        drop(of_the_ended_session);
        assert!(may_show_local_echoes(&room_id));

        drop(of_the_next_session);
        assert!(!may_show_local_echoes(&room_id));
    }

    #[test]
    fn reads_unstable_msc4193_keys() {
        let content = json!({
            "msgtype": "m.image",
            MSC4193_SPOILER_KEY: true,
            MSC4193_SPOILER_REASON_KEY: "ending of the book",
        });
        assert_eq!(
            media_spoiler_from_content(&content),
            Some(MediaSpoiler {
                reason: Some("ending of the book".to_owned())
            })
        );
    }

    #[test]
    fn unstable_flag_without_reason() {
        let content = json!({ MSC4193_SPOILER_KEY: true, MSC4193_SPOILER_REASON_KEY: " " });
        assert_eq!(
            media_spoiler_from_content(&content),
            Some(MediaSpoiler::default())
        );
    }

    #[test]
    fn reads_stable_msc4193_key() {
        let content = json!({ "m.spoiler": { "reason": "gore" } });
        assert_eq!(
            media_spoiler_from_content(&content),
            Some(MediaSpoiler {
                reason: Some("gore".to_owned())
            })
        );
        assert_eq!(
            media_spoiler_from_content(&json!({ "m.spoiler": {} })),
            Some(MediaSpoiler::default())
        );
    }

    #[test]
    fn ignores_missing_or_false_flag() {
        assert_eq!(
            media_spoiler_from_content(&json!({ "msgtype": "m.image" })),
            None
        );
        assert_eq!(
            media_spoiler_from_content(&json!({ MSC4193_SPOILER_KEY: false })),
            None
        );
    }

    #[test]
    fn reads_flag_from_event_json() {
        let event = json!({
            "type": "m.room.message",
            "content": { "msgtype": "m.image", MSC4193_SPOILER_KEY: true },
        });
        assert_eq!(
            media_spoiler_from_event_json(&event.to_string()),
            Some(MediaSpoiler::default())
        );
    }

    fn room(id: &str) -> OwnedRoomId {
        RoomId::parse(id).unwrap_or_else(|error| panic!("{error}"))
    }

    fn session() -> u64 {
        crate::client::session::lifecycle::current_session()
    }

    fn remember(room_id: &str, uri: &str) -> u64 {
        remember_pending_media_spoiler(
            session(),
            room(room_id),
            uri.to_owned(),
            MediaSpoiler::default(),
        )
        .unwrap_or_else(|error| panic!("{error:?}"))
    }

    fn remember_queued(room_id: &str, uri: &str) -> OwnedTransactionId {
        remember(room_id, uri);
        let transaction_id = TransactionId::new();
        media_spoiler_queued(session(), &room(room_id), uri, &transaction_id);
        transaction_id
    }

    fn no_timeline(_: &RoomId) -> bool {
        false
    }

    fn any_timeline(_: &RoomId) -> bool {
        true
    }

    fn is_sent(uri: &str) -> bool {
        pending_media_spoilers()
            .get(uri)
            .is_some_and(|entry| entry.sent)
    }

    #[test]
    fn a_remote_echo_takes_over_the_spoiler() {
        let uri = "mxc://localhost/remote-echo";
        remember("!a:localhost", uri);
        assert_eq!(pending_media_spoiler(uri), Some(MediaSpoiler::default()));
        forget_pending_media_spoiler(uri);
        assert_eq!(pending_media_spoiler(uri), None);
    }

    #[test]
    fn a_cancelled_send_forgets_its_spoiler() {
        let uri = "mxc://localhost/cancelled";
        let other = "mxc://localhost/still-queued";
        remember("!a:localhost", uri);
        remember("!a:localhost", other);
        media_spoiler_queued(session(), &room("!a:localhost"), uri, &TransactionId::new());
        let transaction_id = TransactionId::new();
        media_spoiler_queued(session(), &room("!a:localhost"), uri, &transaction_id);

        media_spoiler_cancelled(session(), &transaction_id);

        assert_eq!(pending_media_spoiler(uri), None);
        assert_eq!(pending_media_spoiler(other), Some(MediaSpoiler::default()));
        forget_pending_media_spoiler(other);
    }

    #[test]
    fn a_sent_event_keeps_its_spoiler_only_while_a_timeline_shows_its_echo() {
        let unshown = "mxc://localhost/sent-unshown";
        let shown = "mxc://localhost/sent-shown";
        let unshown_transaction = remember_queued("!unshown:localhost", unshown);
        let shown_transaction = remember_queued("!shown:localhost", shown);

        media_spoiler_sent(
            session(),
            &room("!unshown:localhost"),
            &unshown_transaction,
            no_timeline,
        );
        media_spoiler_sent(
            session(),
            &room("!shown:localhost"),
            &shown_transaction,
            any_timeline,
        );
        assert_eq!(pending_media_spoiler(unshown), None);
        assert_eq!(pending_media_spoiler(shown), Some(MediaSpoiler::default()));

        forget_sent_media_spoilers(&PENDING_MEDIA_SPOILERS.current(), any_timeline);
        assert_eq!(pending_media_spoiler(shown), Some(MediaSpoiler::default()));
        forget_sent_media_spoilers(&PENDING_MEDIA_SPOILERS.current(), |room_id| {
            room_id != "!shown:localhost"
        });
        assert_eq!(pending_media_spoiler(shown), None);
    }

    #[test]
    fn closing_timelines_keeps_spoilers_of_events_still_queued() {
        let uri = "mxc://localhost/still-queued-on-close";
        remember_queued("!queued:localhost", uri);

        forget_sent_media_spoilers(&PENDING_MEDIA_SPOILERS.current(), |room_id| {
            room_id != "!queued:localhost"
        });

        assert_eq!(pending_media_spoiler(uri), Some(MediaSpoiler::default()));
        forget_pending_media_spoiler(uri);
    }

    /// A timeline that is still being created holds local echoes before it
    /// publishes anything, e.g. while it looks up permissions.
    #[test]
    fn a_timeline_being_created_keeps_the_spoiler_of_an_event_sent_meanwhile() {
        let uri = "mxc://localhost/sent-while-creating";
        let room_id = room("!creating:localhost");
        let transaction_id = remember_queued(room_id.as_str(), uri);
        let lease = LocalEchoLease::acquire(&room_id);

        media_spoiler_sent(session(), &room_id, &transaction_id, may_show_local_echoes);
        assert_eq!(pending_media_spoiler(uri), Some(MediaSpoiler::default()));

        drop(lease);
        assert!(!may_show_local_echoes(&room_id));
        assert_eq!(pending_media_spoiler(uri), None);
    }

    #[test]
    fn the_last_lease_of_a_room_forgets_its_sent_spoilers() {
        let uri = "mxc://localhost/sent-two-timelines";
        let room_id = room("!two:localhost");
        let transaction_id = remember_queued(room_id.as_str(), uri);
        let main = LocalEchoLease::acquire(&room_id);
        let thread = LocalEchoLease::acquire(&room_id);
        media_spoiler_sent(session(), &room_id, &transaction_id, may_show_local_echoes);

        drop(main);
        assert_eq!(pending_media_spoiler(uri), Some(MediaSpoiler::default()));
        drop(thread);
        assert_eq!(pending_media_spoiler(uri), None);
    }

    #[test]
    fn reconciling_after_missed_updates_drops_what_left_the_queue() {
        let queued = "mxc://localhost/reconcile-queued";
        let gone = "mxc://localhost/reconcile-gone";
        let elsewhere = "mxc://localhost/reconcile-elsewhere";
        // Enqueued while the update naming its transaction was missed.
        let queued_id = remember("!r:localhost", queued);
        pending_media_spoiler_enqueued(queued, queued_id);
        remember_queued("!r:localhost", gone);
        remember_queued("!elsewhere:localhost", elsewhere);

        let mut sampled = queued_media_spoilers(session());
        let room_id = room("!r:localhost");
        let sampled_room = sampled.remove(&room_id).unwrap_or_default();
        let queued_transaction = TransactionId::new();
        reconcile_pending_media_spoilers(
            &room_id,
            &sampled_room,
            &HashMap::from([(queued.to_owned(), queued_transaction.clone())]),
            no_timeline,
        );
        media_spoiler_sent(session(), &room_id, &queued_transaction, no_timeline);
        assert_eq!(pending_media_spoiler(queued), None);
        remember_queued("!r:localhost", queued);

        assert_eq!(pending_media_spoiler(queued), Some(MediaSpoiler::default()));
        assert_eq!(pending_media_spoiler(gone), None);
        assert_eq!(
            pending_media_spoiler(elsewhere),
            Some(MediaSpoiler::default())
        );
        forget_pending_media_spoiler(queued);
        forget_pending_media_spoiler(elsewhere);
    }

    /// The order of a lagged update stream: the entries are sampled, then a
    /// new image is remembered and its event is being stored while the
    /// queue's local echoes are read, which do not hold it yet.
    #[test]
    fn reconciling_leaves_spoilers_of_events_still_being_queued_alone() {
        let room_id = room("!lagged:localhost");
        let sent = "mxc://localhost/lagged-sent";
        remember_queued(room_id.as_str(), sent);
        let sampled = queued_media_spoilers(session())
            .remove(&room_id)
            .unwrap_or_default();
        let queuing = "mxc://localhost/lagged-queuing";
        let queuing_id = remember(room_id.as_str(), queuing);

        reconcile_pending_media_spoilers(&room_id, &sampled, &HashMap::new(), no_timeline);

        assert_eq!(pending_media_spoiler(sent), None);
        assert_eq!(
            pending_media_spoiler(queuing),
            Some(MediaSpoiler::default())
        );
        assert!(!is_sent(queuing));
        // Its local echo still finds it masked once it is queued.
        pending_media_spoiler_enqueued(queuing, queuing_id);
        assert_eq!(
            pending_media_spoiler(queuing),
            Some(MediaSpoiler::default())
        );
        forget_pending_media_spoiler(queuing);
    }

    #[test]
    fn reconciling_leaves_a_uri_remembered_again_since_the_sample_alone() {
        let room_id = room("!again:localhost");
        let uri = "mxc://localhost/remembered-again";
        remember_queued(room_id.as_str(), uri);
        let sampled = queued_media_spoilers(session())
            .remove(&room_id)
            .unwrap_or_default();
        remember(room_id.as_str(), uri);

        reconcile_pending_media_spoilers(&room_id, &sampled, &HashMap::new(), no_timeline);

        assert_eq!(pending_media_spoiler(uri), Some(MediaSpoiler::default()));
        assert!(!is_sent(uri));
        forget_pending_media_spoiler(uri);
    }

    #[test]
    fn a_failed_send_forgets_only_its_own_entry() {
        let uri = "mxc://localhost/failed-then-resent";
        let failed = remember("!f:localhost", uri);
        remember("!f:localhost", uri);

        forget_pending_media_spoiler_entry(uri, failed);

        assert_eq!(pending_media_spoiler(uri), Some(MediaSpoiler::default()));
        forget_pending_media_spoiler(uri);
    }

    #[test]
    fn an_ended_session_neither_remembers_nor_touches_spoilers() {
        let ended = session();
        crate::client::session::lifecycle::replace_session_for_tests();
        assert!(
            remember_pending_media_spoiler(
                ended,
                room("!s:localhost"),
                "mxc://localhost/ended".to_owned(),
                MediaSpoiler::default(),
            )
            .is_err()
        );
        assert_eq!(pending_media_spoiler("mxc://localhost/ended"), None);

        let room_id = room("!s:localhost");
        let uri = "mxc://localhost/next-session";
        let transaction_id = remember_queued(room_id.as_str(), uri);
        media_spoiler_sent(ended, &room_id, &transaction_id, no_timeline);
        media_spoiler_cancelled(ended, &transaction_id);
        assert!(queued_media_spoilers(ended).is_empty());
        assert_eq!(pending_media_spoiler(uri), Some(MediaSpoiler::default()));
        assert!(!is_sent(uri));
        forget_pending_media_spoiler(uri);
    }

    #[test]
    fn media_uris_are_read_from_plain_and_encrypted_content() {
        let plain = Raw::<Value>::from_json_string(
            json!({ "msgtype": "m.image", "url": "mxc://localhost/plain" }).to_string(),
        )
        .unwrap_or_else(|error| panic!("{error}"));
        let encrypted = Raw::<Value>::from_json_string(
            json!({ "msgtype": "m.image", "file": { "url": "mxc://localhost/encrypted" } })
                .to_string(),
        )
        .unwrap_or_else(|error| panic!("{error}"));
        assert_eq!(
            media_uri_of_content(&plain).as_deref(),
            Some("mxc://localhost/plain")
        );
        assert_eq!(
            media_uri_of_content(&encrypted).as_deref(),
            Some("mxc://localhost/encrypted")
        );
    }

    #[test]
    fn keeps_compliant_body() {
        let body = "Alice [Spoiler for health] in the movie.";
        let html = "Alice <span data-mx-spoiler=\"health\">lived</span> in the movie.";
        assert_eq!(spoiler_safe_body(body, Some(html)), body);
    }

    #[test]
    fn rebuilds_body_that_leaks_spoiler() {
        let body = "Alice lived happily in the movie.";
        let html = "Alice <span data-mx-spoiler>lived <b>happily</b></span> in the movie.";
        assert_eq!(
            spoiler_safe_body(body, Some(html)),
            "Alice [Spoiler] in the movie."
        );
    }

    #[test]
    fn rebuilds_with_reason_and_multiple_spoilers() {
        let body = "a b c";
        let html = "<p><span data-mx-spoiler='x'>a</span> b <span data-mx-spoiler>c</span></p>";
        assert_eq!(
            spoiler_safe_body(body, Some(html)),
            "[Spoiler for x] b [Spoiler]"
        );
    }

    #[test]
    fn ignores_html_without_spoilers() {
        assert_eq!(spoiler_safe_body("plain", Some("<b>plain</b>")), "plain");
        assert_eq!(spoiler_safe_body("plain", None), "plain");
    }

    #[test]
    fn drops_reply_fallback() {
        let html = "<mx-reply><blockquote>quoted</blockquote></mx-reply>\
                    <span data-mx-spoiler>secret</span>";
        assert_eq!(spoiler_safe_body("secret", Some(html)), "[Spoiler]");
    }

    #[test]
    fn spoiler_fallback_text() {
        assert_eq!(spoiler_fallback(None), "[Spoiler]");
        assert_eq!(spoiler_fallback(Some("")), "[Spoiler]");
        assert_eq!(spoiler_fallback(Some("book")), "[Spoiler for book]");
    }
}
