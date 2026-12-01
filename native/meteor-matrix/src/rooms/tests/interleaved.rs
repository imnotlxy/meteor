//! Everything that changes a room's row, in orders nobody wrote down: each
//! test here takes an account through a run of steps drawn from a seed, and
//! after every step holds what the store and the list have of each room to
//! what working the room out whole from that same store gives.
//!
//! The narrow ways of working a row out are each right for the order of
//! events their own tests put them in. What this adds is the orders between
//! them: a page of history between a sync and a decryption, a restart before
//! rows were worked out, rules changing while a read waits for its receipt.
//!
//! A run is the same every time: the steps come from the seed alone, and
//! nothing here reads a clock. A failure names its seed and lists the steps
//! that led to it.

use super::{
    BOB, Fixture, ME, TestResult, edit_by, encrypted, encrypted_relation, event, in_thread,
    joined_room, me, member, reaction_by, received_at, redaction, room_id, state_event, text_by,
};
use crate::rooms::{
    AcceptedWrites, ApplyContext, RoomRules,
    account::AccountView,
    apply_batch,
    event_log::with_decrypted,
    room_summary,
    row::{Listed, RowWork, checks, worked_out},
};
use crate::send::steps::QueueSteps;
use crate::timelines::write_decrypted;
use meteor_dto::{ComposerDraftData, ComposerDraftSlotData};
use meteor_store::{Staleness, StoredEvent, SyncConnection};
use ruma::{
    EventId, OwnedEventId, OwnedRoomId, OwnedTransactionId, events::RoomAccountDataEventType,
    push::Ruleset, serde::Raw,
};
use serde_json::{Map, Value, json};
use std::{
    collections::{BTreeMap, BTreeSet},
    sync::Arc,
};

const OLD: &str = "!old:localhost";
const NEW: &str = "!new:localhost";
const SIDE: &str = "!side:localhost";
const ROOMS: [&str; 3] = [OLD, NEW, SIDE];
const CAROL: &str = "@carol:localhost";

/// SplitMix64: small, and the same on every machine.
struct Dice(u64);

impl Dice {
    fn roll(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9e37_79b9_7f4a_7c15);
        let mut mixed = self.0;
        mixed = (mixed ^ (mixed >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
        mixed = (mixed ^ (mixed >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
        mixed ^ (mixed >> 31)
    }

    fn below(&mut self, limit: usize) -> usize {
        (self.roll() % limit.max(1) as u64) as usize
    }

    fn chance(&mut self, percent: u64) -> bool {
        self.roll() % 100 < percent
    }

    fn pick<'a, T>(&mut self, of: &'a [T]) -> Option<&'a T> {
        if of.is_empty() {
            return None;
        }
        of.get(self.below(of.len()))
    }

    /// The index of the weight the roll lands in.
    fn weighted(&mut self, weights: &[u64]) -> usize {
        let mut roll = self.roll() % weights.iter().sum::<u64>().max(1);
        for (index, weight) in weights.iter().enumerate() {
            if roll < *weight {
                return index;
            }
            roll -= weight;
        }
        0
    }
}

/// What the test knows of a room, to draw steps that mean something there.
#[derive(Default)]
struct Known {
    joined: bool,
    /// The events the room's timeline holds, with their senders.
    events: Vec<(String, &'static str)>,
    /// Of these, the ones nothing decrypted yet.
    ciphers: Vec<String>,
    /// The holes limited responses left: the token leading into each, and
    /// what the server has there, newest first.
    holes: Vec<(String, Vec<Value>)>,
    /// Messages whose redaction the room has, and which it has yet to get.
    redacted_ahead: Vec<(String, &'static str)>,
}

struct World {
    seed: u64,
    fixture: Fixture,
    queue: QueueSteps,
    rooms: BTreeMap<&'static str, Known>,
    drawn: u32,
    hides_unknown: bool,
    names_rule: bool,
    side_muted: bool,
    carol_ignored: bool,
    /// Rows may wait to be worked out: a write that was to do it failed.
    waiting: bool,
    failed: Vec<OwnedTransactionId>,
    queued: Vec<OwnedTransactionId>,
    /// Sent and yet to come back with sync.
    unechoed: Vec<(&'static str, String)>,
    steps: Vec<String>,
}

fn rules_of(hides_unknown: bool) -> Arc<RoomRules> {
    Arc::new(RoomRules::new(hides_unknown, |draft| {
        String::from_utf8(draft.to_vec()).ok()
    }))
}

/// The account's push rules: the server's, with the display name rule some
/// servers still have and a rule that mutes one room, each or not.
fn ruleset(names_rule: bool, side_muted: bool) -> Value {
    let mut ruleset = serde_json::to_value(Ruleset::server_default(&me())).unwrap_or_default();
    if let Some(rules) = ruleset["override"].as_array_mut() {
        if names_rule {
            rules.insert(
                0,
                json!({
                    "rule_id": ".m.rule.contains_display_name",
                    "default": true,
                    "enabled": true,
                    "conditions": [{ "kind": "contains_display_name" }],
                    "actions": ["notify", { "set_tweak": "highlight" }],
                }),
            );
        }
        if side_muted {
            rules.insert(
                0,
                json!({
                    "rule_id": SIDE,
                    "default": false,
                    "enabled": true,
                    "conditions": [{ "kind": "event_match", "key": "room_id", "pattern": SIDE }],
                    "actions": [],
                }),
            );
        }
    }
    ruleset
}

fn global(event_type: &str, content: Value) -> Value {
    json!({ "type": event_type, "content": content })
}

fn mention(sender: &str, id: &str) -> Value {
    let content = json!({ "msgtype": "m.text", "body": "hey", "m.mentions": { "user_ids": [ME] } });
    event(sender, id, "m.room.message", content)
}

fn unknown_kind(sender: &str, id: &str) -> Value {
    let content = json!({ "msgtype": "org.example.odd", "body": "odd" });
    event(sender, id, "m.room.message", content)
}

fn id_of(event: &Value) -> String {
    event["event_id"].as_str().unwrap_or_default().to_owned()
}

fn sender_of(event: &Value) -> &'static str {
    match event["sender"].as_str() {
        Some(ME) => ME,
        Some(CAROL) => CAROL,
        _ => BOB,
    }
}

impl World {
    async fn new(seed: u64) -> Result<Self, Box<dyn std::error::Error>> {
        let fixture = Fixture::new(&format!("interleaved-{seed}")).await?;
        let queue = QueueSteps::new(fixture.store.clone(), fixture.model.clone(), me());
        let mut world = Self {
            seed,
            fixture,
            queue,
            rooms: ROOMS.iter().map(|room| (*room, Known::default())).collect(),
            drawn: 0,
            hides_unknown: true,
            names_rule: false,
            side_muted: false,
            carol_ignored: false,
            waiting: false,
            failed: Vec::new(),
            queued: Vec::new(),
            unechoed: Vec::new(),
            steps: Vec::new(),
        };
        let mut old = Self::first_answer(Vec::new());
        let tombstone = json!({ "body": "moved", "replacement_room": NEW });
        if let Some(state) = old["required_state"].as_array_mut() {
            state.push(state_event("m.room.tombstone", "", tombstone));
        }
        world.sync(json!({ "rooms": { OLD: old } })).await?;
        let side = Self::first_answer(Vec::new());
        world.sync(json!({ "rooms": { SIDE: side } })).await?;
        for room in [OLD, SIDE] {
            world.known(room).joined = true;
        }
        Ok(world)
    }

    fn first_answer(timeline: Vec<Value>) -> Value {
        let mut room = joined_room(timeline);
        if let Some(state) = room["required_state"].as_array_mut() {
            state.push(member(CAROL, "join", Some("Carol")));
        }
        room["joined_count"] = json!(3);
        room
    }

    fn known(&mut self, room: &'static str) -> &mut Known {
        self.rooms.entry(room).or_default()
    }

    fn next_id(&mut self, prefix: &str) -> String {
        self.drawn += 1;
        format!("${prefix}{}", self.drawn)
    }

    fn note(&mut self, step: String) {
        eprintln!("seed {} step {}: {step}", self.seed, self.steps.len());
        self.steps.push(step);
    }

    /// Takes a response the way the rooms connection does.
    async fn sync(&mut self, body: Value) -> TestResult {
        let batch = Arc::new(self.fixture.next_batch(body)?);
        self.fixture.model.sync_request_leaves();
        self.fixture
            .model
            .apply(batch.clone(), received_at())
            .await?;
        self.queue.settle(&batch).await?;
        // A response takes up what an earlier one could not work out.
        self.waiting = false;
        Ok(())
    }

    fn joined_rooms(&self) -> Vec<&'static str> {
        let joined = self.rooms.iter().filter(|(_, known)| known.joined);
        joined.map(|(room, _)| *room).collect()
    }

    fn a_joined_room(&self, dice: &mut Dice) -> &'static str {
        dice.pick(&self.joined_rooms()).copied().unwrap_or(SIDE)
    }

    fn an_event_of(&self, dice: &mut Dice, room: &'static str) -> Option<(String, &'static str)> {
        let events = &self.rooms.get(room)?.events;
        dice.pick(events).cloned()
    }

    /// An event as the server would send it, of whatever kind the dice give,
    /// about events the room already has where it is about any.
    fn draw_event(&mut self, dice: &mut Dice, room: &'static str) -> Value {
        let sender = *dice
            .pick(&[BOB, BOB, BOB, CAROL, CAROL, ME])
            .unwrap_or(&BOB);
        if dice.chance(30)
            && let Some((late, by)) = self.known(room).redacted_ahead.pop()
        {
            return text_by(by, &late, "words taken back before they came");
        }
        let target = self.an_event_of(dice, room);
        let kind = dice.weighted(&[28, 8, 6, 6, 8, 10, 8, 22, 4, 4]);
        match (kind, target) {
            (0, _) | (2..=6, None) => {
                let id = self.next_id("t");
                text_by(sender, &id, &format!("text {id}"))
            }
            (1, _) => mention(sender, &self.next_id("m")),
            (2, Some((target, _))) => {
                let mut reply = in_thread(&self.next_id("th"), &target, "in the thread");
                reply["sender"] = json!(sender);
                reply
            }
            (3, _) => unknown_kind(sender, &self.next_id("u")),
            (4, Some((target, by))) => {
                let editor = if dice.chance(80) { by } else { sender };
                edit_by(editor, &self.next_id("ed"), &target, "edited")
            }
            (5, Some((target, _))) => reaction_by(sender, &self.next_id("r"), &target, "+"),
            (6, Some((target, _))) => {
                let mut removal = redaction(&self.next_id("x"), &target);
                removal["sender"] = json!(sender);
                removal
            }
            (9, _) => {
                let late = self.next_id("late");
                self.known(room).redacted_ahead.push((late.clone(), sender));
                redaction(&self.next_id("x"), &late)
            }
            (7, target) => {
                let id = self.next_id("c");
                let relation = dice.pick(&["m.annotation", "m.replace", "m.thread"]);
                let mut cipher = match (target, relation) {
                    (Some((target, _)), Some(relation)) if dice.chance(40) => {
                        encrypted_relation(&id, relation, &target)
                    }
                    _ => encrypted(&id),
                };
                cipher["sender"] = json!(sender);
                cipher
            }
            _ => {
                let name = dice.pick(&["Me", "Myself", "Someone"]).unwrap_or(&"Me");
                let content = json!({ "membership": "join", "displayname": name });
                let mut own = event(ME, &self.next_id("n"), "m.room.member", content);
                own["state_key"] = json!(ME);
                own
            }
        }
    }

    /// The room's timeline has `events` now.
    fn stored(&mut self, room: &'static str, events: &[Value]) {
        let known = self.known(room);
        for event in events {
            let id = id_of(event);
            if known.events.iter().any(|(stored, _)| *stored == id) {
                continue;
            }
            if event["type"] == "m.room.encrypted" {
                known.ciphers.push(id.clone());
            }
            known.events.push((id, sender_of(event)));
        }
    }

    async fn messages_arrive(&mut self, dice: &mut Dice) -> TestResult {
        let room = self.a_joined_room(dice);
        let count = 1 + dice.below(3);
        let events: Vec<Value> = (0..count).map(|_| self.draw_event(dice, room)).collect();
        let ids: Vec<String> = events.iter().map(id_of).collect();
        let mut entry = json!({ "timeline": events });
        let mut hole = None;
        if dice.chance(25) {
            let token = self.next_id("hole");
            let missed = 1 + dice.below(3);
            let inside: Vec<Value> = (0..missed).map(|_| self.draw_event(dice, room)).collect();
            entry["prev_batch"] = json!(token);
            entry["limited"] = json!(true);
            hole = Some((token, inside));
        }
        self.note(format!(
            "sync {room} {ids:?} hole {:?}",
            hole.as_ref().map(|hole| &hole.0)
        ));
        self.stored(room, &events);
        self.known(room).holes.extend(hole);
        self.sync(json!({ "rooms": { room: entry } })).await
    }

    async fn a_page_fills_a_hole(&mut self, dice: &mut Dice) -> TestResult {
        let with_holes: Vec<&'static str> = self
            .rooms
            .iter()
            .filter(|(_, known)| known.joined && !known.holes.is_empty())
            .map(|(room, _)| *room)
            .collect();
        let Some(room) = dice.pick(&with_holes).copied() else {
            return Ok(());
        };
        let at = dice.below(self.known(room).holes.len());
        let (token, inside) = self.known(room).holes.remove(at);
        let owned_room = room_id(room);
        let from = token.clone();
        let gap = self
            .fixture
            .store
            .read(move |tx| Ok(tx.gaps_with_token(&owned_room, &from)?.into_iter().next()))
            .await?;
        let Some(gap) = gap else {
            // Sync replaced the hole with a newer one: nothing leads there.
            self.note(format!("page {room} {token}: the hole is gone"));
            return Ok(());
        };
        let mut page = inside.clone();
        if dice.chance(25) {
            let twice = page[dice.below(page.len())].clone();
            page.push(twice);
        }
        let mut end = None;
        if dice.chance(25) {
            let further = self.next_id("hole");
            let behind = vec![self.draw_event(dice, room)];
            self.known(room).holes.push((further.clone(), behind));
            end = Some(further);
        }
        self.note(format!(
            "page {room} {token} {:?} then {end:?}",
            page.iter().map(id_of).collect::<Vec<_>>()
        ));
        let raws = page
            .iter()
            .map(|event| Raw::new(event).map(Raw::cast_unchecked))
            .collect::<Result<Vec<_>, _>>()?;
        self.fixture
            .model
            .take_in_page(&room_id(room), Some(gap), raws, end)
            .await?;
        self.stored(room, &inside);
        Ok(())
    }

    /// What an event turns out to be once its key is here.
    fn draw_clear(&mut self, dice: &mut Dice, room: &'static str, stored: &StoredEvent) -> Value {
        let target = self.an_event_of(dice, room);
        let (event_type, content) = match (dice.weighted(&[30, 15, 12, 12, 10, 8, 6]), target) {
            (1, _) => (
                "m.room.message",
                json!({ "msgtype": "m.text", "body": "hey", "m.mentions": { "user_ids": [ME] } }),
            ),
            (2, Some((target, _))) => (
                "m.reaction",
                json!({ "m.relates_to": { "rel_type": "m.annotation", "event_id": target, "key": "+" } }),
            ),
            (3, Some((target, _))) => (
                "m.room.message",
                json!({
                    "msgtype": "m.text",
                    "body": "* hey",
                    "m.new_content": { "msgtype": "m.text", "body": "hey" },
                    "m.mentions": { "user_ids": [ME] },
                    "m.relates_to": { "rel_type": "m.replace", "event_id": target },
                }),
            ),
            (4, Some((target, _))) => (
                "m.room.message",
                json!({
                    "msgtype": "m.text",
                    "body": "in the thread",
                    "m.relates_to": { "rel_type": "m.thread", "event_id": target },
                }),
            ),
            (5, Some((target, _))) => ("m.room.redaction", json!({ "redacts": target })),
            (6, _) => (
                "m.room.message",
                json!({ "msgtype": "org.example.odd", "body": "odd" }),
            ),
            _ => (
                "m.room.message",
                json!({ "msgtype": "m.text", "body": "now readable" }),
            ),
        };
        json!({
            "type": event_type,
            "content": content,
            "event_id": stored.event_id,
            "sender": stored.sender,
            "origin_server_ts": 1,
            "room_id": stored.room_id,
        })
    }

    /// Keys arrive for a few events, of one room or several, and what they
    /// open is stored in one write: an event may be in it twice.
    async fn events_are_decrypted(&mut self, dice: &mut Dice) -> TestResult {
        let mut waiting: Vec<(&'static str, String)> = Vec::new();
        for (room, known) in &self.rooms {
            waiting.extend(known.ciphers.iter().map(|id| (*room, id.clone())));
        }
        if waiting.is_empty() {
            return Ok(());
        }
        let mut chosen = Vec::new();
        for _ in 0..1 + dice.below(3) {
            if !waiting.is_empty() {
                chosen.push(waiting.remove(dice.below(waiting.len())));
            }
        }
        let mut clears = Vec::new();
        for (room, id) in &chosen {
            let (owned_room, event_id) = (room_id(room), EventId::parse(id)?);
            let stored = self
                .fixture
                .store
                .read(move |tx| tx.event(&owned_room, &event_id))
                .await?
                .ok_or("an event the room took in is not stored")?;
            let clear = self.draw_clear(dice, room, &stored);
            let clear = Raw::new(&clear)?.cast_unchecked();
            clears.push(with_decrypted(&stored, clear, Vec::new()));
            self.known(room).ciphers.retain(|cipher| cipher != id);
        }
        if dice.chance(25) {
            let twice = clears[dice.below(clears.len())].clone();
            clears.push(twice);
        }
        self.note(format!(
            "decrypt {:?}",
            clears
                .iter()
                .map(|clear| (
                    clear.event_id.as_str(),
                    clear.decrypted.as_ref().map(|raw| raw.json().get())
                ))
                .collect::<Vec<_>>()
        ));
        let rooms: BTreeSet<OwnedRoomId> = chosen.iter().map(|(room, _)| room_id(room)).collect();
        let rows = self.fixture.model.row_refresh();
        self.fixture
            .store
            .write_replayable(move |tx| write_decrypted(tx, &clears, &rows))
            .await?;
        self.fixture.model.publish_refreshed(rooms).await?;
        Ok(())
    }

    async fn a_receipt_arrives(&mut self, dice: &mut Dice) -> TestResult {
        let room = self.a_joined_room(dice);
        let Some((event_id, _)) = self.an_event_of(dice, room) else {
            return Ok(());
        };
        let reader = if dice.chance(75) { ME } else { BOB };
        let mut receipt = json!({ "ts": 1 + dice.below(5) });
        if dice.chance(30) {
            receipt["thread_id"] = json!("main");
        }
        self.note(format!("receipt {room} {event_id} of {reader}"));
        self.sync(json!({ "extensions": { "receipts": { "rooms": { room: {
            "type": "m.receipt",
            "content": { event_id: { "m.read": { reader: receipt } } },
        } } } } }))
        .await
    }

    async fn the_user_reads(&mut self, dice: &mut Dice) -> TestResult {
        let room = self.a_joined_room(dice);
        if dice.chance(25) {
            self.note(format!("read of {room} taken back"));
            let room_id = room_id(room);
            let taken_back = self.fixture.model.restore_local_read(&room_id, None);
            return Ok(taken_back.await?);
        }
        let read = match self.an_event_of(dice, room) {
            Some((event_id, _)) if dice.chance(85) => event_id,
            _ => "$nothing-stored".to_owned(),
        };
        self.note(format!("read {room} up to {read}"));
        let read = OwnedEventId::try_from(read)?;
        let room_id = room_id(room);
        let marked = self.fixture.model.mark_read_locally(&room_id, read);
        Ok(marked.await?)
    }

    async fn the_queue_changes(&mut self, dice: &mut Dice) -> TestResult {
        let room = self.a_joined_room(dice);
        match dice.below(6) {
            0 | 1 => {
                self.note(format!("queue a message in {room}"));
                let txn_id = self.queue.message(&room_id(room), "on its way").await?;
                self.queued.push(txn_id);
            }
            2 => {
                let event_id = self.next_id("sent");
                self.note(format!("the server takes a message as {event_id}"));
                let sent = OwnedEventId::try_from(event_id.clone())?;
                if let Some((sent_in, txn_id)) = self.queue.send_next(sent).await? {
                    self.queued.retain(|queued| *queued != txn_id);
                    let room = ROOMS.iter().find(|room| **room == sent_in.as_str());
                    self.unechoed.extend(room.map(|room| (*room, event_id)));
                }
            }
            3 => {
                self.note("the server refuses a message".to_owned());
                if let Some(txn_id) = self.queue.fail_next().await? {
                    self.queued.retain(|queued| *queued != txn_id);
                    self.failed.push(txn_id);
                }
            }
            4 => {
                if let Some(txn_id) = self.failed.pop() {
                    self.note("a refused message is tried again".to_owned());
                    if self.queue.retry(&txn_id).await? {
                        self.queued.push(txn_id);
                    }
                }
            }
            _ => {
                let txn_id = self.failed.pop().or_else(|| self.queued.pop());
                if let Some(txn_id) = txn_id {
                    self.note("a message is taken off the queue".to_owned());
                    self.queue.discard(&txn_id).await?;
                }
            }
        }
        Ok(())
    }

    async fn a_sent_message_comes_back(&mut self, dice: &mut Dice) -> TestResult {
        if self.unechoed.is_empty() {
            return Ok(());
        }
        let (room, event_id) = self.unechoed.remove(dice.below(self.unechoed.len()));
        if !self.rooms.get(room).is_some_and(|known| known.joined) {
            return Ok(());
        }
        self.note(format!("sync brings back {event_id} in {room}"));
        let echo = text_by(ME, &event_id, "on its way");
        self.stored(room, std::slice::from_ref(&echo));
        self.sync(json!({ "rooms": { room: { "timeline": [echo] } } }))
            .await
    }

    async fn a_draft_changes(&mut self, dice: &mut Dice) -> TestResult {
        let room = self.a_joined_room(dice);
        let text = if dice.chance(70) { "a draft" } else { "" };
        self.note(format!("draft {text:?} in {room}"));
        let draft = ComposerDraftData {
            plain_text: text.to_owned(),
            ..ComposerDraftData::default()
        };
        let room_id = room_id(room);
        let slot = ComposerDraftSlotData::Message;
        let saved = self.queue.queue().save_draft(&room_id, None, slot, draft);
        saved.await.map_err(|error| error.message.into())
    }

    fn draw_direct(&mut self, dice: &mut Dice) -> Value {
        let mut content = Map::new();
        for target in [BOB, CAROL, "carol@example.org"] {
            let rooms: Vec<&str> = ROOMS.into_iter().filter(|_| dice.chance(30)).collect();
            if !rooms.is_empty() {
                content.insert(target.to_owned(), json!(rooms));
            }
        }
        Value::Object(content)
    }

    /// Account data as the dice change it, each kind or not.
    fn draw_account_data(&mut self, dice: &mut Dice) -> Vec<Value> {
        let mut events = Vec::new();
        if dice.chance(45) {
            events.push(global("m.direct", self.draw_direct(dice)));
        }
        if dice.chance(35) {
            self.carol_ignored = !self.carol_ignored;
            let ignored = if self.carol_ignored {
                json!({ CAROL: {} })
            } else {
                json!({})
            };
            events.push(global(
                "m.ignored_user_list",
                json!({ "ignored_users": ignored }),
            ));
        }
        if dice.chance(35) || events.is_empty() {
            self.names_rule = dice.chance(50);
            self.side_muted = dice.chance(30);
            let rules = json!({ "global": ruleset(self.names_rule, self.side_muted) });
            events.push(global("m.push_rules", rules));
        }
        events
    }

    /// The room the old one was replaced by comes and goes, which the old
    /// room's row reads through.
    fn draw_move(&mut self, dice: &mut Dice) -> Value {
        if self.known(NEW).joined {
            self.known(NEW).joined = false;
            return json!({ "required_state": [member(ME, "leave", None)] });
        }
        let first = self.draw_event(dice, NEW);
        self.stored(NEW, std::slice::from_ref(&first));
        self.known(NEW).joined = true;
        let mut room = Self::first_answer(vec![first]);
        if dice.chance(50)
            && let Some(state) = room["required_state"].as_array_mut()
        {
            let create = json!({ "room_version": "11", "predecessor": { "room_id": OLD } });
            state.push(state_event("m.room.create", "", create));
        }
        room
    }

    async fn account_data_arrives(&mut self, dice: &mut Dice) -> TestResult {
        let events = self.draw_account_data(dice);
        let mut body = json!({ "extensions": { "account_data": { "global": events } } });
        if dice.chance(35) {
            body["rooms"] = json!({ NEW: self.draw_move(dice) });
        }
        if dice.chance(15) {
            // The write that works the rows out after the response fails.
            let mut fails = self.fixture.model.settling_fails_after.lock();
            if let Ok(fails) = fails.as_mut() {
                **fails = Some(0);
            }
            drop(fails);
            self.note(format!("sync, with the rows left behind: {body}"));
            self.sync(body).await?;
            let mut fails = self.fixture.model.settling_fails_after.lock();
            let failed = fails.as_mut().is_ok_and(|fails| fails.take().is_none());
            drop(fails);
            self.waiting = failed;
            return Ok(());
        }
        self.note(format!("sync {body}"));
        self.sync(body).await
    }

    async fn the_new_room_moves(&mut self, dice: &mut Dice) -> TestResult {
        match dice.below(4) {
            0 if self.known(NEW).joined => {
                self.note("leave the new room by command".to_owned());
                self.known(NEW).joined = false;
                self.fixture.model.mark_left(&room_id(NEW)).await?;
            }
            1 if !self.known(NEW).joined => {
                self.note("join the new room by command".to_owned());
                self.fixture.model.mark_joined(&room_id(NEW)).await?;
                // Only sync makes it a room that events arrive in.
            }
            _ => {
                let entry = self.draw_move(dice);
                self.note(format!("sync the new room: {entry}"));
                self.sync(json!({ "rooms": { NEW: entry } })).await?;
            }
        }
        Ok(())
    }

    async fn account_data_changes_here(&mut self, dice: &mut Dice) -> TestResult {
        let model = self.fixture.model.clone();
        match dice.below(3) {
            0 => {
                let room = self.a_joined_room(dice);
                let content = self.draw_direct(dice);
                self.note(format!("m.direct taken in for {room}: {content}"));
                let content = serde_json::from_value(content)?;
                model.store_direct_chats(&room_id(room), &content).await?;
            }
            1 => {
                self.names_rule = !self.names_rule;
                self.note(format!(
                    "the account's rules change here: {}",
                    self.names_rule
                ));
                let rules: Ruleset =
                    serde_json::from_value(ruleset(self.names_rule, self.side_muted))?;
                model.accept_account_ruleset(move |_| rules).await?;
                self.waiting = false;
            }
            _ => {
                self.side_muted = !self.side_muted;
                self.note(format!("the side room is muted here: {}", self.side_muted));
                let rules: Ruleset =
                    serde_json::from_value(ruleset(self.names_rule, self.side_muted))?;
                model.accept_ruleset(room_id(SIDE), move |_| rules).await?;
            }
        }
        Ok(())
    }

    async fn the_room_changes(&mut self, dice: &mut Dice) -> TestResult {
        let room = self.a_joined_room(dice);
        let entry = match dice.below(5) {
            0 => {
                let name = dice.pick(&["Here", "There"]).unwrap_or(&"Here");
                json!({ "required_state": [state_event("m.room.name", "", json!({ "name": name }))] })
            }
            1 => {
                let level = dice.pick(&[0, 50, 100]).unwrap_or(&50);
                let levels = json!({ "users": { BOB: 50 }, "notifications": { "room": level } });
                json!({ "required_state": [state_event("m.room.power_levels", "", levels)] })
            }
            2 => json!({ "joined_count": 2 + dice.below(3), "invited_count": dice.below(2) }),
            3 => {
                let name = dice.pick(&["Me", "Myself"]).unwrap_or(&"Me");
                json!({ "required_state": [member(ME, "join", Some(name))] })
            }
            _ => json!({ "heroes": [{ "user_id": BOB, "name": "Bob" }] }),
        };
        self.note(format!("sync {room}: {entry}"));
        self.sync(json!({ "rooms": { room: entry } })).await
    }

    async fn the_rooms_data_changes(&mut self, dice: &mut Dice) -> TestResult {
        let room = self.a_joined_room(dice);
        let (event_type, content) = if dice.chance(50) {
            ("m.marked_unread", json!({ "unread": dice.chance(50) }))
        } else if dice.chance(50) {
            (
                "m.tag",
                json!({ "tags": { "m.favourite": { "order": 0.5 } } }),
            )
        } else {
            ("m.tag", json!({ "tags": {} }))
        };
        let data = json!({ "type": event_type, "content": content });
        if dice.chance(50) {
            self.note(format!("sync data of {room}: {data}"));
            let rooms = json!({ room: [data] });
            return self
                .sync(json!({ "extensions": { "account_data": { "rooms": rooms } } }))
                .await;
        }
        self.note(format!("data of {room} taken in here: {data}"));
        let event_type = RoomAccountDataEventType::from(event_type);
        let raw = Raw::new(&data)?.cast_unchecked();
        let room_id = room_id(room);
        let model = &self.fixture.model;
        let accepted = model.accept_room_account_data(&room_id, event_type, raw);
        Ok(accepted.await?)
    }

    async fn restarted(self, hides_unknown: bool) -> Result<Self, Box<dyn std::error::Error>> {
        let Self {
            seed,
            fixture,
            queue,
            rooms,
            drawn,
            names_rule,
            side_muted,
            carol_ignored,
            unechoed,
            steps,
            ..
        } = self;
        drop(queue);
        let fixture = fixture.reopened_with(rules_of(hides_unknown)).await?;
        let queue = QueueSteps::new(fixture.store.clone(), fixture.model.clone(), me());
        Ok(Self {
            seed,
            fixture,
            queue,
            rooms,
            drawn,
            hides_unknown,
            names_rule,
            side_muted,
            carol_ignored,
            waiting: false,
            // Whatever the queue held is left to it.
            failed: Vec::new(),
            queued: Vec::new(),
            unechoed,
            steps,
        })
    }

    /// A response is committed with its `pos`, and the process ends before
    /// the rows it reached were worked out.
    async fn a_response_then_the_end(
        mut self,
        dice: &mut Dice,
    ) -> Result<Self, Box<dyn std::error::Error>> {
        let events = self.draw_account_data(dice);
        let body = json!({ "extensions": { "account_data": { "global": events } } });
        self.note(format!("sync, and the process ends: {body}"));
        let batch = self.fixture.next_batch(body)?;
        let rules = rules_of(self.hides_unknown);
        self.fixture
            .store
            .write_replayable(move |tx| {
                let context = ApplyContext {
                    user_id: &me(),
                    rules: &rules,
                    received_at: received_at(),
                    pack_revisions: &Default::default(),
                    accepted: &AcceptedWrites::default(),
                };
                apply_batch(tx, &batch, &context)?;
                tx.set_sync_pos(SyncConnection::Rooms, &batch.pos)
            })
            .await?;
        let hides_unknown = self.hides_unknown;
        self.restarted(hides_unknown).await
    }

    async fn step(mut self, dice: &mut Dice) -> Result<Self, Box<dyn std::error::Error>> {
        match dice.weighted(&[30, 12, 16, 8, 6, 8, 4, 4, 7, 5, 5, 5, 4, 3, 2, 2]) {
            0 => self.messages_arrive(dice).await?,
            1 => self.a_page_fills_a_hole(dice).await?,
            2 => self.events_are_decrypted(dice).await?,
            3 => self.a_receipt_arrives(dice).await?,
            4 => self.the_user_reads(dice).await?,
            5 => self.the_queue_changes(dice).await?,
            6 => self.a_sent_message_comes_back(dice).await?,
            7 => self.a_draft_changes(dice).await?,
            8 => self.account_data_arrives(dice).await?,
            9 => self.account_data_changes_here(dice).await?,
            10 => self.the_new_room_moves(dice).await?,
            11 => self.the_room_changes(dice).await?,
            12 => self.the_rooms_data_changes(dice).await?,
            13 => {
                let hides_unknown = if dice.chance(40) {
                    !self.hides_unknown
                } else {
                    self.hides_unknown
                };
                self.note(format!("restart, hiding unknown kinds: {hides_unknown}"));
                return self.restarted(hides_unknown).await;
            }
            14 => {
                self.hides_unknown = !self.hides_unknown;
                self.note(format!("hiding unknown kinds: {}", self.hides_unknown));
                let hides_unknown = self.hides_unknown;
                self.fixture
                    .model
                    .set_hide_unknown_msgtypes(hides_unknown)
                    .await?;
                self.waiting = false;
            }
            _ => return self.a_response_then_the_end(dice).await,
        }
        Ok(self)
    }

    /// Holds the store and the list to what working every room out whole
    /// from the store gives.
    async fn check(&self) -> TestResult {
        // Rows that waited for a decryption go out with the next ones.
        self.fixture
            .model
            .publish_refreshed(BTreeSet::new())
            .await?;
        let rules = rules_of(self.hides_unknown);
        let may_wait = self.waiting;
        let (mut wrong, expected) = self
            .fixture
            .store
            .read(move |tx| {
                let account = AccountView::read(tx, &me())?;
                let mut wrong = Vec::new();
                let mut expected = BTreeMap::new();
                for room in tx.rooms()? {
                    let room_id = room.room_id.clone();
                    // A row a command wrote ahead of sync stands as written,
                    // until something has every row worked out again.
                    let by_hand = checks::is_by_hand(&room_id);
                    let whole = if by_hand && room.stale != Staleness::Row {
                        room.clone()
                    } else {
                        worked_out(tx, room.clone(), &RowWork::everything(), &rules, &account)?
                    };
                    if room.stale == Staleness::Row {
                        if !may_wait {
                            wrong.push(format!("{room_id} waits to be worked out"));
                        }
                    } else if whole != room {
                        wrong.push(format!(
                            "the row of {room_id} is {room:?}, previewed by {:?}\n    and whole {whole:?}, previewed by {:?}",
                            room.preview.as_deref().map(String::from_utf8_lossy),
                            whole.preview.as_deref().map(String::from_utf8_lossy),
                        ));
                    }
                    let summary = room_summary(tx, &whole, &rules, &account)?;
                    let listed = Listed::of_summary(summary.as_ref())?;
                    let stored = tx.listed_row(&room_id)?;
                    if let Some(stored) = stored.filter(|stored| stored.stale == Staleness::Fresh) {
                        let counts = (stored.unread, stored.mentions);
                        let whole_counts =
                            (listed.unread.unread_count, listed.unread.unread_mentions_count);
                        if stored.summary != listed.summary || counts != whole_counts {
                            wrong.push(format!(
                                "the stored summary of {room_id} is {:?} {counts:?}\n    and whole {:?} {whole_counts:?}",
                                stored.summary.as_deref().map(String::from_utf8_lossy),
                                listed.summary.as_deref().map(String::from_utf8_lossy),
                            ));
                        }
                    }
                    let summary = summary.map(serde_json::to_value).transpose();
                    expected.insert(room_id, summary.unwrap_or_default());
                }
                Ok((wrong, expected))
            })
            .await?;
        for (room_id, expected) in &expected {
            let shown = self.fixture.try_row(room_id.as_str())?;
            if shown != *expected {
                wrong.push(format!(
                    "the list shows of {room_id} {shown:?}\n    and whole {expected:?}"
                ));
            }
        }
        for row in self.fixture.model.snapshot().rows.iter() {
            if !expected.contains_key(&row.room_id) {
                wrong.push(format!(
                    "the list shows {}, which is not stored",
                    row.room_id
                ));
            }
        }
        if wrong.is_empty() {
            return Ok(());
        }
        Err(format!(
            "seed {} went wrong after step {}:\n  {}\nsteps:\n  {}",
            self.seed,
            self.steps.len().saturating_sub(1),
            wrong.join("\n  "),
            self.steps.join("\n  ")
        )
        .into())
    }
}

/// Runs `steps` steps for each seed, checking after each. The seeds are
/// spread over several tests so that each stays well within the time a test
/// may take, and they run side by side.
async fn run(seeds: std::ops::Range<u64>, steps: usize) -> TestResult {
    for seed in seeds {
        let mut dice = Dice(seed);
        let mut world = World::new(seed).await?;
        world.check().await?;
        for _ in 0..steps {
            world = world.step(&mut dice).await?;
            world.check().await?;
        }
    }
    Ok(())
}

const STEPS: usize = 120;

/// For looking further than the seeds every run takes:
///
/// ```sh
/// METEOR_ROW_SEEDS=100..130 cargo nextest run -p meteor-matrix --run-ignored only more_seeds
/// ```
#[tokio::test(crate = "crate::testing::scoped")]
#[ignore = "takes the seeds named in METEOR_ROW_SEEDS, as FROM..TO"]
async fn more_seeds_leave_rows_as_working_them_out_whole_does() -> TestResult {
    let seeds = std::env::var("METEOR_ROW_SEEDS")?;
    let (from, to) = seeds
        .split_once("..")
        .ok_or("METEOR_ROW_SEEDS is not FROM..TO")?;
    run(from.parse()?..to.parse()?, STEPS).await
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn steps_in_any_order_leave_rows_as_working_them_out_whole_does_1() -> TestResult {
    run(0..4, STEPS).await
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn steps_in_any_order_leave_rows_as_working_them_out_whole_does_2() -> TestResult {
    run(4..8, STEPS).await
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn steps_in_any_order_leave_rows_as_working_them_out_whole_does_3() -> TestResult {
    run(8..12, STEPS).await
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn steps_in_any_order_leave_rows_as_working_them_out_whole_does_4() -> TestResult {
    run(12..16, STEPS).await
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn steps_in_any_order_leave_rows_as_working_them_out_whole_does_5() -> TestResult {
    run(16..20, STEPS).await
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn steps_in_any_order_leave_rows_as_working_them_out_whole_does_6() -> TestResult {
    run(20..24, STEPS).await
}
