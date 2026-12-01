//! One sequence of events and its four readers: the room's preview, its
//! unread count, what search indexes, and the timeline's aggregator. They
//! read the events in their own ways and at their own pace, and after every
//! event of the sequence they have to say the same of it.
//!
//! Search is read the way its index is kept: an event's [`EventEffect`]
//! names the messages to read anew, and nothing else is. An effect that
//! names the wrong message, or none, leaves the index behind the others.

use super::{
    BOB, Fixture, ME, ROOM, TestResult, edit_by, encrypted, encrypted_relation, event, in_thread,
    me, reaction_by, redaction, room_id, rules, state_event, text, text_by, update,
};
use crate::rooms::event_log::walk_newest_first;
use crate::search::{EventEffect, MessageState};
use crate::timelines::{effect_of, message_state, timeline_event};
use meteor_store::StoredEvent;
use meteor_timeline::{
    aggregator::{Aggregator, RoomContext},
    item::{ItemContent, ItemId},
};
use ruma::{EventId, OwnedEventId, OwnedUserId, owned_user_id};
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, BTreeSet},
    ops::ControlFlow,
};

const CAROL: &str = "@carol:localhost";
const DAVE: &str = "@dave:localhost";

/// What a reader makes of an event that shows.
#[derive(Clone, Debug, PartialEq, Eq)]
enum Read {
    Text(String),
    Undecrypted,
    /// Shown as something search has no words of, by the name the room
    /// list has for it.
    Kind(&'static str),
}

impl Read {
    /// Whether search holds it, or holds it back for its key.
    fn is_searched(&self) -> bool {
        matches!(self, Self::Text(_) | Self::Undecrypted)
    }

    /// Whether it leaves the room unread.
    fn is_a_message(&self) -> bool {
        !matches!(self, Self::Kind("roomEvent"))
    }
}

async fn stored_oldest_first(
    fixture: &Fixture,
) -> Result<Vec<StoredEvent>, meteor_store::StoreError> {
    let room = room_id(ROOM);
    fixture
        .store
        .read(move |tx| {
            let mut events = Vec::new();
            walk_newest_first(tx, &room, |event| {
                events.push(event.clone());
                Ok(ControlFlow::<()>::Continue(()))
            })?;
            events.reverse();
            Ok(events)
        })
        .await
}

/// What the timeline shows of `events`, oldest first, to an account
/// ignoring `ignored`.
fn timeline_reads(
    events: &[StoredEvent],
    ignored: &BTreeSet<OwnedUserId>,
    hide_unknown_msgtypes: bool,
) -> Vec<(StoredEvent, Read)> {
    let own_user_id = me();
    let context = RoomContext {
        own_user_id: &own_user_id,
        power_levels: None,
        push: None,
        hide_unknown_msgtypes,
        is_direct: false,
        ignored,
    };
    let mut aggregator = Aggregator::default();
    for event in events {
        aggregator.apply(timeline_event(event), &context);
    }
    let mut reads = Vec::new();
    for event in events {
        let item = aggregator.item(&ItemId::Event(event.event_id.clone()), &context);
        let read = match item.map(|item| item.content) {
            Some(ItemContent::Message(msgtype)) => Read::Text(msgtype.body().to_owned()),
            Some(ItemContent::UnableToDecrypt) => Read::Undecrypted,
            Some(ItemContent::Sticker(_)) => Read::Kind("sticker"),
            Some(ItemContent::Poll(_)) => Read::Kind("poll"),
            Some(ItemContent::Call(_)) => Read::Kind("call"),
            Some(ItemContent::RoomEvent(_)) => Read::Kind("roomEvent"),
            // A deleted message leaves a bubble in the timeline alone.
            Some(ItemContent::Redacted(_)) | None => continue,
        };
        reads.push((event.clone(), read));
    }
    reads
}

/// What search makes of every event that it takes for a message, read from
/// the store all over: what indexing the room from nothing gives.
async fn index_reads(
    fixture: &Fixture,
    events: &[StoredEvent],
) -> Result<Vec<(StoredEvent, Read)>, meteor_store::StoreError> {
    let events = events.to_vec();
    fixture
        .store
        .read(move |tx| {
            let mut reads = Vec::new();
            for event in events {
                let read = match effect_of(&event) {
                    EventEffect::Undecrypted => Read::Undecrypted,
                    EventEffect::Message => match message_state(tx, &rules(), &me(), &event)? {
                        MessageState::Readable { texts, .. } => Read::Text(texts.concat()),
                        MessageState::Undecrypted => Read::Undecrypted,
                        MessageState::Gone => continue,
                    },
                    EventEffect::Replaces(_) | EventEffect::Redacts(_) | EventEffect::None => {
                        continue;
                    }
                };
                reads.push((event, read));
            }
            Ok(reads)
        })
        .await
}

/// A search index kept as the indexer keeps the real one: by the effects of
/// the events that came since it last looked, and of those it holds back
/// for their keys.
#[derive(Default)]
struct Index {
    seen: BTreeSet<OwnedEventId>,
    messages: BTreeMap<OwnedEventId, Indexed>,
    undecrypted: BTreeSet<OwnedEventId>,
}

struct Indexed {
    text: String,
    /// The edits the message stood with when it was read, which a redaction
    /// of one of them finds the message by.
    edits: Vec<String>,
}

impl Index {
    /// Takes in what is new of `events`. Returns the effect of each new
    /// event.
    async fn take_in(
        &mut self,
        fixture: &Fixture,
        events: &[StoredEvent],
    ) -> Result<Vec<(String, EventEffect)>, meteor_store::StoreError> {
        let mut effects = Vec::new();
        let mut affected = BTreeSet::new();
        let mut taken_away = BTreeSet::new();
        for event in events {
            let is_new = self.seen.insert(event.event_id.clone());
            if !is_new && !self.undecrypted.contains(&event.event_id) {
                continue;
            }
            let effect = effect_of(event);
            if is_new {
                effects.push((event.event_id.to_string(), effect.clone()));
            }
            self.undecrypted.remove(&event.event_id);
            match effect {
                EventEffect::Undecrypted => {
                    self.undecrypted.insert(event.event_id.clone());
                }
                EventEffect::Message => {
                    affected.insert(event.event_id.clone());
                }
                EventEffect::Replaces(message) => {
                    affected.insert(message);
                }
                EventEffect::Redacts(target) => {
                    affected.insert(target.clone());
                    taken_away.insert(target);
                }
                EventEffect::None => {}
            }
        }
        for target in &taken_away {
            let edited = self
                .messages
                .iter()
                .filter(|(_, message)| message.edits.iter().any(|edit| edit == target.as_str()));
            affected.extend(edited.map(|(message, _)| message.clone()));
        }
        let room = room_id(ROOM);
        let read = affected.clone();
        let states = fixture
            .store
            .read(move |tx| {
                let mut states = Vec::new();
                for event_id in read {
                    let state = match tx.event(&room, &event_id)? {
                        Some(event) => Some(message_state(tx, &rules(), &me(), &event)?),
                        None => None,
                    };
                    states.push((event_id, state));
                }
                Ok(states)
            })
            .await?;
        for (event_id, state) in states {
            match state {
                Some(MessageState::Readable { texts, edits, .. }) => {
                    let text = texts.concat();
                    self.messages.insert(event_id, Indexed { text, edits });
                }
                Some(MessageState::Gone) => {
                    self.messages.remove(&event_id);
                }
                // Held back among the undecrypted, if it is known at all.
                Some(MessageState::Undecrypted) => {}
                None if taken_away.contains(&event_id) => {
                    self.messages.remove(&event_id);
                }
                None => {}
            }
        }
        Ok(effects)
    }

    /// What it holds, in the order of `events`.
    fn reads(&self, events: &[StoredEvent]) -> Reads {
        let mut reads = Vec::new();
        for event in events {
            let read = match self.messages.get(&event.event_id) {
                Some(message) => Read::Text(message.text.clone()),
                None if self.undecrypted.contains(&event.event_id) => Read::Undecrypted,
                None => continue,
            };
            reads.push((event.event_id.to_string(), read));
        }
        reads
    }
}

/// The events that show, oldest first, by their IDs.
type Reads = Vec<(String, Read)>;

fn ids(reads: &[(StoredEvent, Read)]) -> Reads {
    reads
        .iter()
        .map(|(event, read)| (event.event_id.to_string(), read.clone()))
        .collect()
}

/// What each reader says of the room.
struct Readings {
    /// What the room's main timeline shows.
    timeline: Reads,
    /// What the timeline shows of every thread and sender, as far as search
    /// has words for it.
    timeline_searched: Reads,
    /// The messages of [`Self::timeline`] since the user's own last one.
    timeline_unread: u64,
    preview: Option<(String, Read)>,
    unread: u64,
    /// The index as its effects left it.
    indexed: Reads,
    /// The index read from the store all over.
    reindexed: Reads,
    /// The effects of the events that were new.
    effects: Vec<(String, EventEffect)>,
}

impl Readings {
    async fn of(fixture: &Fixture, index: &mut Index) -> Result<Self, Box<dyn std::error::Error>> {
        let events = stored_oldest_first(fixture).await?;
        let ignored = BTreeSet::from([owned_user_id!("@carol:localhost")]);
        let hides_unknown = fixture.model.hides_unknown_msgtypes();

        // Search indexes threads too, and leaves out whom the account
        // ignores only when it shows a hit.
        let everything = timeline_reads(&events, &BTreeSet::new(), hides_unknown);
        let timeline_searched = ids(&everything)
            .into_iter()
            .filter(|(_, read)| read.is_searched())
            .collect();
        let main: Vec<_> = timeline_reads(&events, &ignored, hides_unknown)
            .into_iter()
            .filter(|(event, _)| event.thread_root.is_none())
            .collect();
        let own_latest = main.iter().rposition(|(event, _)| event.sender == me());
        let since = &main[own_latest.map_or(0, |index| index + 1)..];
        let timeline_unread = since.iter().filter(|(_, read)| read.is_a_message()).count();

        let row = fixture.row(ROOM)?;
        let shown = &row["lastMessage"];
        let preview = match shown["preview"]["type"].as_str() {
            None => None,
            Some("text") => Some(Read::Text(
                shown["preview"]["body"].as_str().unwrap_or("").to_owned(),
            )),
            Some("unableToDecrypt") => Some(Read::Undecrypted),
            Some("sticker") => Some(Read::Kind("sticker")),
            Some("poll") => Some(Read::Kind("poll")),
            Some("call") => Some(Read::Kind("call")),
            Some("roomEvent") => Some(Read::Kind("roomEvent")),
            Some(other) => return Err(format!("a preview of type {other}").into()),
        };
        let preview_event = shown["eventId"].as_str().unwrap_or("").to_owned();

        // The messages, that is: what the user was notified of stays
        // counted after a redaction, which the row's count is.
        let room = room_id(ROOM);
        let stored = fixture.store.read(move |tx| tx.room(&room)).await?;
        let unread = stored.ok_or("the room is not stored")?.unread_messages;

        let effects = index.take_in(fixture, &events).await?;
        Ok(Self {
            timeline: ids(&main),
            timeline_searched,
            timeline_unread: timeline_unread as u64,
            preview: preview.map(|read| (preview_event, read)),
            unread,
            indexed: index.reads(&events),
            reindexed: ids(&index_reads(fixture, &events).await?),
            effects,
        })
    }

    /// Checks the four readers against each other.
    fn agree(&self, step: &str) {
        assert_eq!(self.indexed, self.timeline_searched, "{step}: search");
        assert_eq!(
            self.reindexed, self.timeline_searched,
            "{step}: search anew"
        );
        assert_eq!(
            self.preview.as_ref(),
            self.timeline.last(),
            "{step}: the preview"
        );
        assert_eq!(self.unread, self.timeline_unread, "{step}: unread messages");
    }
}

/// Checks the four readers against each other. Returns what the room's main
/// timeline shows, for the test to check against what it expects, and the
/// effects on the index of what was new.
async fn agreed(
    fixture: &Fixture,
    index: &mut Index,
    step: &str,
) -> Result<(Reads, Vec<(String, EventEffect)>), Box<dyn std::error::Error>> {
    let readings = Readings::of(fixture, index).await?;
    readings.agree(step);
    Ok((readings.timeline, readings.effects))
}

fn at(mut event: Value, ts: u64) -> Value {
    event["origin_server_ts"] = json!(ts);
    event
}

fn text_read(id: &str, body: &str) -> (String, Read) {
    (id.to_owned(), Read::Text(body.to_owned()))
}

fn kind_read(id: &str, kind: &'static str) -> (String, Read) {
    (id.to_owned(), Read::Kind(kind))
}

fn event_id(id: &str) -> OwnedEventId {
    match EventId::parse(id) {
        Ok(event_id) => event_id,
        Err(error) => panic!("{id}: {error}"),
    }
}

fn replaces(id: &str) -> EventEffect {
    EventEffect::Replaces(event_id(id))
}

fn redacts(id: &str) -> EventEffect {
    EventEffect::Redacts(event_id(id))
}

fn sticker(id: &str, mut content: Value) -> Value {
    content["body"] = json!("a wave");
    content["url"] = json!("mxc://localhost/wave");
    content["info"] = json!({});
    event(BOB, id, "m.sticker", content)
}

fn poll(id: &str) -> Value {
    event(
        BOB,
        id,
        "org.matrix.msc3381.poll.start",
        json!({
            "org.matrix.msc1767.text": "Lunch?",
            "org.matrix.msc3381.poll.start": {
                "question": { "org.matrix.msc1767.text": "Lunch?" },
                "answers": [
                    { "id": "a", "org.matrix.msc1767.text": "Yes" },
                    { "id": "b", "org.matrix.msc1767.text": "No" },
                ],
            },
        }),
    )
}

const NAME_EVENT: &str = "$state-m.room.name-";

/// One step of a sequence: what comes, how it bears on the search index,
/// and what the room's main timeline shows after the user's own message
/// once it is in.
type Step = (&'static str, Value, EventEffect, Reads);

async fn agreed_through(fixture: &Fixture, index: &mut Index, steps: Vec<Step>) -> TestResult {
    let mine = text_read("$mine", "mine");
    for (step, event, effect, after_mine) in steps {
        let new = event["event_id"].as_str().unwrap_or_default().to_owned();
        fixture.sync_room(ROOM, update(vec![event])).await?;
        // The row of an event that may yet be decrypted waits for that.
        fixture.model.refresh(BTreeSet::new()).await?;
        let expected: Vec<_> = std::iter::once(mine.clone()).chain(after_mine).collect();
        let (reads, effects) = agreed(fixture, index, step).await?;
        assert_eq!(reads, expected, "{step}");
        assert_eq!(effects, [(new, effect)], "{step}: its effect on the index");
    }
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_preview_the_unread_count_search_and_the_timeline_read_events_alike() -> TestResult {
    let fixture = Fixture::new("readers-agree").await?;
    let mut index = Index::default();
    fixture
        .global_data(
            "m.ignored_user_list",
            json!({ "ignored_users": { CAROL: {} } }),
        )
        .await?;
    fixture
        .joined(ROOM, vec![text_by(ME, "$mine", "mine")])
        .await?;
    let mine = text_read("$mine", "mine");
    let (reads, _) = agreed(&fixture, &mut index, "own message").await?;
    assert_eq!(reads, std::slice::from_ref(&mine));

    let steps: Vec<Step> = vec![
        (
            "a message",
            text("$plain", "plain"),
            EventEffect::Message,
            vec![text_read("$plain", "plain")],
        ),
        (
            "a message to be edited",
            text("$edited", "before"),
            EventEffect::Message,
            vec![text_read("$plain", "plain"), text_read("$edited", "before")],
        ),
        (
            "an edit",
            at(edit_by(BOB, "$edit1", "$edited", "after"), 200),
            replaces("$edited"),
            vec![text_read("$plain", "plain"), text_read("$edited", "after")],
        ),
        (
            "a later edit",
            at(edit_by(BOB, "$edit2", "$edited", "later"), 300),
            replaces("$edited"),
            vec![text_read("$plain", "plain"), text_read("$edited", "later")],
        ),
        (
            "an edit by someone else",
            at(edit_by(DAVE, "$forged", "$edited", "forged"), 400),
            replaces("$edited"),
            vec![text_read("$plain", "plain"), text_read("$edited", "later")],
        ),
        (
            "the latest edit",
            at(edit_by(BOB, "$edit3", "$edited", "taken back"), 500),
            replaces("$edited"),
            vec![
                text_read("$plain", "plain"),
                text_read("$edited", "taken back"),
            ],
        ),
        (
            "the latest edit redacted",
            redaction("$redact_edit3", "$edit3"),
            redacts("$edit3"),
            vec![text_read("$plain", "plain"), text_read("$edited", "later")],
        ),
        (
            "another message",
            text("$gone", "gone"),
            EventEffect::Message,
            vec![
                text_read("$plain", "plain"),
                text_read("$edited", "later"),
                text_read("$gone", "gone"),
            ],
        ),
        (
            "that message redacted",
            redaction("$redact_gone", "$gone"),
            redacts("$gone"),
            vec![text_read("$plain", "plain"), text_read("$edited", "later")],
        ),
        (
            "a reaction",
            reaction_by(BOB, "$reaction", "$plain", "👍"),
            EventEffect::None,
            vec![text_read("$plain", "plain"), text_read("$edited", "later")],
        ),
        (
            "a message of an ignored user",
            text_by(CAROL, "$ignored", "ignored"),
            EventEffect::Message,
            vec![text_read("$plain", "plain"), text_read("$edited", "later")],
        ),
        (
            "a reply in a thread",
            in_thread("$reply", "$plain", "in the thread"),
            EventEffect::Message,
            vec![text_read("$plain", "plain"), text_read("$edited", "later")],
        ),
        (
            "an event whose key is missing",
            encrypted("$utd"),
            EventEffect::Undecrypted,
            vec![
                text_read("$plain", "plain"),
                text_read("$edited", "later"),
                ("$utd".to_owned(), Read::Undecrypted),
            ],
        ),
        (
            "a message after it",
            text("$last", "last"),
            EventEffect::Message,
            vec![
                text_read("$plain", "plain"),
                text_read("$edited", "later"),
                ("$utd".to_owned(), Read::Undecrypted),
                text_read("$last", "last"),
            ],
        ),
    ];
    agreed_through(&fixture, &mut index, steps).await?;

    let so_far = [
        text_read("$plain", "plain"),
        text_read("$edited", "later"),
        ("$utd".to_owned(), Read::Undecrypted),
        text_read("$last", "last"),
    ];
    let with = |more: &[(String, Read)]| -> Reads { so_far.iter().chain(more).cloned().collect() };
    let place = text_read("$place", "the pier");
    let renamed = kind_read(NAME_EVENT, "roomEvent");
    let wave = kind_read("$sticker", "sticker");
    let lunch = kind_read("$poll", "poll");
    let location = json!({ "msgtype": "m.location", "body": "the pier", "geo_uri": "geo:1,2" });
    let more: Vec<Step> = vec![
        (
            "an edit of an edit",
            at(edit_by(BOB, "$edit_of_edit", "$edit2", "twice"), 600),
            replaces("$edit2"),
            with(&[]),
        ),
        (
            "an edit of a redacted edit",
            at(edit_by(BOB, "$edit_of_gone", "$edit3", "of nothing"), 700),
            replaces("$edit3"),
            with(&[]),
        ),
        (
            "a location",
            event(BOB, "$place", "m.room.message", location),
            EventEffect::Message,
            with(std::slice::from_ref(&place)),
        ),
        (
            "a state event",
            state_event("m.room.name", "", json!({ "name": "Renamed" })),
            EventEffect::None,
            with(&[place.clone(), renamed.clone()]),
        ),
        (
            "a message that says it edits the state event",
            at(edit_by(BOB, "$edit_state", NAME_EVENT, "no name"), 800),
            replaces(NAME_EVENT),
            with(&[place.clone(), renamed.clone()]),
        ),
        (
            "a sticker",
            sticker("$sticker", json!({})),
            EventEffect::None,
            with(&[place.clone(), renamed.clone(), wave.clone()]),
        ),
        (
            "a poll",
            poll("$poll"),
            EventEffect::None,
            with(&[place.clone(), renamed.clone(), wave.clone(), lunch.clone()]),
        ),
        (
            "a redaction of the first edit",
            redaction("$redact_edit1", "$edit1"),
            redacts("$edit1"),
            with(&[place.clone(), renamed.clone(), wave.clone(), lunch.clone()]),
        ),
        (
            "a redaction of the edit in effect",
            redaction("$redact_edit2", "$edit2"),
            redacts("$edit2"),
            vec![
                text_read("$plain", "plain"),
                text_read("$edited", "before"),
                ("$utd".to_owned(), Read::Undecrypted),
                text_read("$last", "last"),
                place,
                renamed,
                wave,
                lunch,
            ],
        ),
    ];
    agreed_through(&fixture, &mut index, more).await
}

/// A relation stays in the clear, so the room list and the unread count know
/// a reaction and an edit for what they are before their keys come, and say
/// nothing of them. The timeline shows that something is there which it
/// can't read, as does search.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_relation_whose_key_is_missing_shows_only_in_the_timeline() -> TestResult {
    let fixture = Fixture::new("unread-relations").await?;
    fixture
        .joined(
            ROOM,
            vec![text_by(ME, "$mine", "mine"), text("$plain", "plain")],
        )
        .await?;
    let relations = vec![
        encrypted_relation("$reaction", "m.annotation", "$plain"),
        encrypted_relation("$edit", "m.replace", "$plain"),
    ];
    fixture.sync_room(ROOM, update(relations)).await?;
    fixture.model.refresh(BTreeSet::new()).await?;

    assert_eq!(fixture.preview_event(ROOM)?.as_deref(), Some("$plain"));
    assert_eq!(fixture.preview_body(ROOM)?.as_deref(), Some("plain"));
    let room = room_id(ROOM);
    let stored = fixture.store.read(move |tx| tx.room(&room)).await?;
    assert_eq!(stored.map(|room| room.unread_messages), Some(1));

    let events = stored_oldest_first(&fixture).await?;
    let unread = |reads: Vec<(StoredEvent, Read)>| -> Vec<String> {
        let unread = reads
            .into_iter()
            .filter(|(_, read)| *read == Read::Undecrypted);
        unread
            .map(|(event, _)| event.event_id.to_string())
            .collect()
    };
    assert_eq!(
        unread(timeline_reads(&events, &BTreeSet::new(), true)),
        ["$reaction", "$edit"]
    );
    assert_eq!(
        unread(index_reads(&fixture, &events).await?),
        ["$reaction", "$edit"]
    );
    Ok(())
}

/// A room with the user's own message and one of Bob's, then `events`.
async fn readings_after(
    name: &str,
    events: Vec<Value>,
) -> Result<(Fixture, Index, Readings), Box<dyn std::error::Error>> {
    let fixture = Fixture::new(name).await?;
    let mut index = Index::default();
    fixture
        .joined(
            ROOM,
            vec![text_by(ME, "$mine", "mine"), text("$plain", "plain")],
        )
        .await?;
    Readings::of(&fixture, &mut index).await?.agree("before");
    fixture.sync_room(ROOM, update(events)).await?;
    fixture.model.refresh(BTreeSet::new()).await?;
    let readings = Readings::of(&fixture, &mut index).await?;
    Ok((fixture, index, readings))
}

fn odd_message(relates_to: Value) -> Value {
    let content = json!({ "msgtype": "m.text", "body": "odd", "m.relates_to": relates_to });
    event(BOB, "$odd", "m.room.message", content)
}

fn before() -> Reads {
    vec![text_read("$mine", "mine"), text_read("$plain", "plain")]
}

fn with_odd(read: Read) -> Reads {
    let mut reads = before();
    reads.push(("$odd".to_owned(), read));
    reads
}

/// Relations that are not what they should be, which the readers take
/// alike all the same.
#[tokio::test(crate = "crate::testing::scoped")]
async fn malformed_relations_read_alike() -> TestResult {
    // Nothing keeps an event whose relation is no object or names no event
    // ID.
    for (name, relates_to) in [
        ("text", json!("nonsense")),
        ("number", json!({ "rel_type": "m.replace", "event_id": 5 })),
    ] {
        let events = vec![odd_message(relates_to)];
        let (_, _, readings) = readings_after(&format!("malformed-{name}"), events).await?;
        readings.agree(name);
        assert_eq!(readings.timeline, before(), "{name}");
        assert_eq!(readings.effects, [], "{name}");
    }

    // A replacement that brings nothing to replace with shows nowhere, and
    // changes nothing of what it names.
    let unfinished = json!({ "rel_type": "m.replace", "event_id": "$plain" });
    let (_, _, readings) =
        readings_after("malformed-unfinished", vec![odd_message(unfinished)]).await?;
    readings.agree("no new content");
    assert_eq!(readings.timeline, before());
    assert_eq!(readings.effects, [("$odd".to_owned(), replaces("$plain"))]);

    // A relation of a kind nobody knows leaves a message a message.
    let unknown = json!({ "rel_type": "org.example.rel", "event_id": "$plain" });
    let (_, _, readings) = readings_after("malformed-unknown", vec![odd_message(unknown)]).await?;
    readings.agree("an unknown relation");
    assert_eq!(readings.timeline, with_odd(Read::Text("odd".to_owned())));
    assert_eq!(
        readings.effects,
        [("$odd".to_owned(), EventEffect::Message)]
    );
    Ok(())
}

// What follows are the events the readers do not read alike today. Each is
// held to what every reader says of it, so that a change to any of them
// shows here and is made knowingly.

/// A replacement that names no event: the timeline and search take it for
/// the message it is without one, the room list and the unread count for an
/// edit, which shows nothing.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_replacement_of_nothing_shows_in_the_timeline_and_search_only() -> TestResult {
    let aimless = odd_message(json!({ "rel_type": "m.replace" }));
    let (_, _, readings) = readings_after("replaces-nothing", vec![aimless]).await?;

    let shown = with_odd(Read::Text("odd".to_owned()));
    assert_eq!(readings.timeline, shown);
    assert_eq!(readings.indexed, shown);
    assert_eq!(readings.reindexed, shown);
    assert_eq!(
        readings.effects,
        [("$odd".to_owned(), EventEffect::Message)]
    );
    assert_eq!(readings.preview, Some(text_read("$plain", "plain")));
    assert_eq!((readings.unread, readings.timeline_unread), (1, 2));
    Ok(())
}

/// Only an `m.room.message` is edited here. Something else that says it
/// replaces an event shows nowhere in the timeline and leaves the room read,
/// but the room list previews it as what it would be on its own.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_sticker_that_says_it_replaces_shows_in_the_room_list_only() -> TestResult {
    let content = json!({
        "m.relates_to": { "rel_type": "m.replace", "event_id": "$plain" },
        "m.new_content": { "body": "a wave", "url": "mxc://localhost/wave", "info": {} },
    });
    let (_, _, readings) =
        readings_after("sticker-replaces", vec![sticker("$odd", content)]).await?;

    assert_eq!(readings.timeline, before());
    assert_eq!(readings.indexed, before());
    assert_eq!(readings.reindexed, before());
    assert_eq!(readings.effects, [("$odd".to_owned(), EventEffect::None)]);
    assert_eq!(readings.preview, Some(kind_read("$odd", "sticker")));
    assert_eq!((readings.unread, readings.timeline_unread), (1, 1));
    Ok(())
}

/// What decrypts to another encrypted event, which only a made-up event
/// does: the timeline shows that it can't read it and the room counts as
/// unread for it, the room list passes over it, and search has nothing to
/// wait for.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_payload_that_is_encrypted_again_shows_in_the_timeline_only() -> TestResult {
    let (fixture, mut index, readings) =
        readings_after("encrypted-again", vec![encrypted("$odd")]).await?;
    readings.agree("before its key");
    assert_eq!(readings.timeline, with_odd(Read::Undecrypted));

    let payload = encrypted("$inner")["content"].clone();
    fixture
        .decrypt(ROOM, "$odd", "m.room.encrypted", payload)
        .await?;
    let readings = Readings::of(&fixture, &mut index).await?;

    assert_eq!(readings.timeline, with_odd(Read::Undecrypted));
    assert_eq!((readings.unread, readings.timeline_unread), (2, 2));
    assert_eq!(readings.preview, Some(text_read("$plain", "plain")));
    assert_eq!(readings.indexed, before());
    assert_eq!(readings.reindexed, before());
    Ok(())
}

/// A message of a type the settings hide shows neither in the timeline nor
/// in the room list. It still leaves the room unread, and search finds it.
/// With the setting off, everything shows it.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_hidden_message_type_still_counts_as_unread_and_is_searched() -> TestResult {
    let custom = json!({ "msgtype": "org.example.weather", "body": "sunny" });
    let events = vec![event(BOB, "$odd", "m.room.message", custom)];
    let (fixture, mut index, readings) = readings_after("hidden-type", events).await?;

    let found = with_odd(Read::Text("sunny".to_owned()));
    assert_eq!(readings.timeline, before());
    assert_eq!(readings.preview, Some(text_read("$plain", "plain")));
    assert_eq!((readings.unread, readings.timeline_unread), (2, 1));
    assert_eq!(readings.indexed, found);
    assert_eq!(readings.reindexed, found);
    assert_eq!(
        readings.effects,
        [("$odd".to_owned(), EventEffect::Message)]
    );

    fixture.model.set_hide_unknown_msgtypes(false).await?;
    let readings = Readings::of(&fixture, &mut index).await?;
    readings.agree("shown");
    assert_eq!(readings.timeline, found);
    Ok(())
}

/// A call shows in the room list by the notification that rang for it,
/// which is no message to the unread count or to search. The timeline
/// shows the call itself.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_call_is_previewed_by_its_notification_and_leaves_the_room_read() -> TestResult {
    let membership = |id: &str, membership: &str| {
        event(
            BOB,
            id,
            "org.matrix.msc4143.rtc.member",
            json!({
                "application": { "type": "m.call", "m.call.intent": "video" },
                "slot_id": "m.call#ROOM",
                "member": { "id": "BOB", "device_id": "BOB", "membership": membership },
                "msc4354_sticky_key": "BOB",
            }),
        )
    };
    let notification = event(
        BOB,
        "$ring",
        "org.matrix.msc4075.rtc.notification",
        json!({
            "slot_id": "m.call#ROOM",
            "notification_type": "ring",
            "m.mentions": { "user_ids": [ME], "room": false },
            "sender_ts": 100,
            "lifetime": 90_000,
            "m.call.intent": "video",
        }),
    );
    let events = vec![
        membership("$in", "join"),
        notification,
        membership("$out", "leave"),
    ];
    let (_, _, readings) = readings_after("call", events).await?;

    assert_eq!(readings.preview, Some(kind_read("$ring", "call")));
    assert_eq!(readings.timeline.last(), Some(&kind_read("$ring", "call")));
    assert_eq!(readings.unread, 1);
    assert_eq!(readings.indexed, before());
    assert_eq!(readings.reindexed, before());
    let none = |id: &str| (id.to_owned(), EventEffect::None);
    assert_eq!(readings.effects, [none("$in"), none("$ring"), none("$out")]);
    Ok(())
}
