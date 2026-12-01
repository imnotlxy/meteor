//! Everything that decides what sync tells of, in orders nobody wrote down:
//! each test here takes the running app through a run of steps drawn from a
//! seed, and after every step holds what it told of to two things.
//!
//! One is a small model of the telling itself, which says what each step
//! tells of: the events asked about, which of them wait for a key, and the
//! one told of last. It asks the unread walk what is unread and notifies,
//! and so does not decide that again.
//!
//! The other are the properties the telling is for, which hold whatever the
//! model says:
//!
//! - An event is told of only while the unread walk takes it for unread and
//!   notifying, in a room the room list shows, with the device's switches
//!   allowing it.
//! - No event is told of twice.
//! - Nothing is said to read differently once it is read.
//! - At the end, with every key there, the newest unread event that
//!   notifies in each room was told of, unless the run itself gave a reason
//!   not to: it came with the room, a newer event was told of in its place,
//!   or the rules or switches of the moment it was looked at left it out.
//!   A run that never changes rules or switches has only the first two.
//!
//! A run is the same every time: the steps come from the seed alone, and
//! nothing here reads a clock. A failure names its seed and its steps.

use super::*;
use crate::rooms::event_log::with_decrypted;
use crate::runtime::Session;
use meteor_rules::verdict::Role;
use std::collections::{BTreeMap, BTreeSet};
use std::ops::ControlFlow;

const NEW: &str = "!new:localhost";
/// Where the wait for the keys of a response ends.
const KEYS_WAITED: &str = "timelines.keys.waited";
const STEPS: usize = 45;
/// As `ASKED_PER_ROOM` of the telling.
const ASKED_AT_A_TIME: usize = 64;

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

    fn pick<T: Clone>(&mut self, of: &[T]) -> Option<T> {
        if of.is_empty() {
            return None;
        }
        of.get(self.below(of.len())).cloned()
    }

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

/// Why an event that arrived was never told of.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Reason {
    /// It came with its room, or the room was not one to tell of then.
    NotNews,
    /// A newer event of its room was told of.
    Superseded,
    /// It could be read, and the rules or switches of that moment left it
    /// out.
    PassedOver,
    /// It was read by the time it was looked at.
    Read,
}

/// An unread event as the unread walk has it.
#[derive(Clone, Debug)]
struct Unread {
    id: String,
    notifies: bool,
    highlights: bool,
    /// It stands for itself and was not taken back.
    stands: bool,
    undecrypted: bool,
}

/// What the telling keeps of a room.
#[derive(Default)]
struct Watched {
    /// Oldest first, with whether its key is still waited for.
    asked: Vec<(String, bool)>,
    /// The event told of last, and whether as unreadable.
    standing: Option<(String, bool)>,
}

type Told = Vec<(String, String)>;

/// A response whose keys are waited for: where its wait ends, and which of
/// its events wait in which room.
type HeldResponse = (Arc<pause::Pause>, BTreeMap<&'static str, Vec<String>>);

struct World {
    seed: u64,
    live: Live,
    /// Bob's device, whose keys never reach Alice: what it encrypts reads
    /// only once a step says its key came.
    sender: Sender,
    /// Without steps that change rules, switches or which rooms are shown.
    steady: bool,
    joined: BTreeSet<&'static str>,
    outdated: BTreeSet<&'static str>,
    muted: BTreeSet<&'static str>,
    mentions_only: BTreeSet<&'static str>,
    carol_ignored: bool,
    switches: NotificationSwitches,
    /// What each room's timeline holds, with who sent it.
    events: BTreeMap<&'static str, Vec<(String, &'static str)>>,
    ciphers: Vec<(&'static str, String)>,
    redacted: BTreeSet<String>,
    watched: BTreeMap<&'static str, Watched>,
    held: Option<HeldResponse>,
    told: BTreeSet<String>,
    reasons: BTreeMap<String, Reason>,
    heard: usize,
    drawn: u32,
    marks: u32,
    steps: Vec<String>,
}

fn event(sender: &str, id: &str, event_type: &str, content: Value) -> Value {
    json!({
        "type": event_type,
        "sender": sender,
        "event_id": id,
        "origin_server_ts": 10,
        "content": content,
    })
}

/// Stands for an event Bob's device has yet to encrypt: what it relates
/// to stays in the clear, as it does on the wire.
fn cipher(id: &str, relation: Option<(&str, &str)>) -> Value {
    let mut content = json!({ "msgtype": "m.text", "body": "secret" });
    if let Some((rel_type, target)) = relation {
        content["m.relates_to"] = json!({ "rel_type": rel_type, "event_id": target });
    }
    event(BOB, id, "m.room.encrypted", content)
}

impl World {
    async fn new(seed: u64, steady: bool) -> Self {
        let live = live(&format!("live-interleaved-{seed}-{steady}")).await;
        let switches = NotificationSwitches {
            enabled: true,
            mentions_only: false,
        };
        live.app
            .manager
            .settings()
            .set_notification_switches(switches);
        if let Some(session) = live._account.session() {
            session.sync.encryption_set_up_tried().await;
        }
        let device = TestDevice::new(&live.app.server, BOB, "BOB").await;
        let sent = device.outgoing.send_pending().await;
        assert!(sent.is_ok(), "{sent:?}");
        let sender = Sender { device };
        sender.share_key_with_nobody().await;
        Self {
            seed,
            live,
            sender,
            steady,
            joined: BTreeSet::from([ROOM, OTHER]),
            outdated: BTreeSet::new(),
            muted: BTreeSet::new(),
            mentions_only: BTreeSet::new(),
            carol_ignored: false,
            switches,
            events: BTreeMap::new(),
            ciphers: Vec::new(),
            redacted: BTreeSet::new(),
            watched: BTreeMap::new(),
            held: None,
            told: BTreeSet::new(),
            reasons: BTreeMap::new(),
            heard: 0,
            drawn: 0,
            marks: 0,
            steps: Vec::new(),
        }
    }

    fn session(&self) -> Arc<Session> {
        match self.live._account.session() {
            Some(session) => session,
            None => panic!("no session"),
        }
    }

    fn next_id(&mut self, prefix: &str) -> String {
        self.drawn += 1;
        format!("${prefix}{}", self.drawn)
    }

    fn note(&mut self, step: String) {
        self.steps.push(step);
    }

    fn fail(&self, what: String) -> ! {
        let steps = self.steps.join("\n  ");
        panic!(
            "seed {} (steady: {}): {what}\n  {steps}",
            self.seed, self.steady
        );
    }

    fn rooms_to_write_in(&self) -> Vec<&'static str> {
        self.joined.iter().copied().collect()
    }

    fn an_event_of(&self, dice: &mut Dice, room: &'static str) -> Option<(String, &'static str)> {
        dice.pick(self.events.get(room).map_or(&[][..], Vec::as_slice))
    }

    /// The unread events of the room, newest first, as the unread walk has
    /// them. `None` for a room the user is not in.
    async fn unread(&self, room: &'static str) -> Option<Vec<Unread>> {
        let Ok(room_id) = ruma::RoomId::parse(room) else {
            panic!("{room}");
        };
        let walked = self
            .session()
            .rooms
            .look_at_unread(room_id, |room| {
                let mut unread = Vec::new();
                room.walk(|event, counted| {
                    let reading = &counted.reading;
                    unread.push(Unread {
                        id: event.event_id.to_string(),
                        notifies: counted.verdict.is_some_and(|verdict| verdict.notifies),
                        highlights: counted.verdict.is_some_and(|verdict| verdict.highlights),
                        stands: reading.role == Role::Own && !reading.redacted,
                        undecrypted: reading.undecrypted,
                    });
                    ControlFlow::<()>::Continue(())
                })?;
                Ok(unread)
            })
            .await;
        match walked {
            Ok(unread) => unread,
            Err(error) => panic!("{error}"),
        }
    }

    fn qualifies(&self, unread: &Unread) -> bool {
        let switches = self.switches;
        switches.enabled
            && unread.stands
            && unread.notifies
            && (unread.highlights || !switches.mentions_only)
    }

    /// What the telling does when it looks at the events it is asked about
    /// in `room`.
    async fn look(&mut self, room: &'static str, told: &mut Told) {
        let asked = match self.watched.get(room) {
            Some(watched) if !watched.asked.is_empty() => watched.asked.clone(),
            _ => return,
        };
        let Some(unread) = self.unread(room).await else {
            self.forget(room, Reason::NotNews);
            return;
        };
        if !self.switches.enabled {
            self.settle(room, &asked, Vec::new(), Reason::PassedOver);
            return;
        }
        let mut kept = Vec::new();
        let mut met = 0;
        for event in &unread {
            let Some(asked_of) = asked.iter().find(|(id, _)| *id == event.id) else {
                continue;
            };
            met += 1;
            if event.undecrypted && asked_of.1 {
                return;
            }
            if self.qualifies(event) {
                if self.outdated.contains(room) {
                    self.forget(room, Reason::NotNews);
                    return;
                }
                told.push(("tell".to_owned(), event.id.clone()));
                self.settle(room, &asked, kept, Reason::Superseded);
                self.reasons.remove(&event.id);
                if let Some(watched) = self.watched.get_mut(room) {
                    watched.standing = Some((event.id.clone(), event.undecrypted));
                }
                return;
            }
            if event.undecrypted {
                kept.insert(0, asked_of.clone());
            } else {
                self.reasons.insert(event.id.clone(), Reason::PassedOver);
            }
            if met == asked.len() {
                break;
            }
        }
        self.settle(room, &asked, kept, Reason::Read);
    }

    /// Leaves `kept` asked about, and gives the rest `reason` unless they
    /// have one.
    fn settle(
        &mut self,
        room: &'static str,
        asked: &[(String, bool)],
        kept: Vec<(String, bool)>,
        reason: Reason,
    ) {
        for (id, _) in asked {
            if !kept.iter().any(|(kept, _)| kept == id) {
                self.reasons.entry(id.clone()).or_insert(reason);
            }
        }
        self.watched.entry(room).or_default().asked = kept;
    }

    fn forget(&mut self, room: &'static str, reason: Reason) {
        if let Some(watched) = self.watched.remove(room) {
            for (id, _) in watched.asked {
                self.reasons.entry(id).or_insert(reason);
            }
        }
    }

    /// What the telling does when the event it told of last in `room` can
    /// be read.
    async fn look_again(&mut self, room: &'static str, told: &mut Told) {
        let Some((id, as_unreadable)) = self
            .watched
            .get(room)
            .and_then(|watched| watched.standing.clone())
        else {
            return;
        };
        let unread = self.unread(room).await;
        let event = unread.into_iter().flatten().find(|unread| unread.id == id);
        let standing = match event {
            Some(event) if !self.qualifies(&event) => {
                told.push(("withdraw".to_owned(), id));
                None
            }
            Some(_) if self.outdated.contains(room) => None,
            Some(event) if event.undecrypted == as_unreadable => Some((id, as_unreadable)),
            Some(event) if event.undecrypted => Some((id, as_unreadable)),
            Some(_) => {
                told.push(("replace".to_owned(), id.clone()));
                Some((id, false))
            }
            None => None,
        };
        if let Some(watched) = self.watched.get_mut(room) {
            watched.standing = standing;
        }
    }

    /// The account's push rules as the rooms are set now.
    fn rules(&self) -> Value {
        let defaults = ruma::push::Ruleset::server_default(&owned_user(ALICE));
        let mut ruleset = serde_json::to_value(defaults).unwrap_or_default();
        for room in &self.muted {
            let rule = json!({
                "rule_id": room, "default": false, "enabled": true, "actions": [],
                "conditions": [{ "kind": "event_match", "key": "room_id", "pattern": room }],
            });
            if let Some(rules) = ruleset["override"].as_array_mut() {
                rules.insert(0, rule);
            }
        }
        let quiet = self.mentions_only.iter().map(
            |room| json!({ "rule_id": room, "default": false, "enabled": true, "actions": [] }),
        );
        ruleset["room"] = json!(quiet.collect::<Vec<_>>());
        json!({ "type": "m.push_rules", "content": { "global": ruleset } })
    }

    /// An event as the server would send it, of whatever kind the dice
    /// give, about events the room already has where it is about any.
    fn draw_event(&mut self, dice: &mut Dice, room: &'static str, ciphers: bool) -> Value {
        let other = dice.pick(&[BOB, BOB, CAROL]).unwrap_or(BOB);
        let target = self.an_event_of(dice, room);
        let cipher_weight = if ciphers { 22 } else { 0 };
        let kind = dice.weighted(&[26, 12, 8, 6, 6, 8, 8, 8, cipher_weight]);
        let thread = |id: &str, sender: &str, root: &str| {
            let mut reply = message(id, sender, "in the thread");
            reply["content"]["m.relates_to"] = json!({ "rel_type": "m.thread", "event_id": root });
            reply
        };
        match (kind, target) {
            (1, _) => {
                let mut event = mention(&self.next_id("m"), "Alice: look");
                event["sender"] = json!(other);
                event
            }
            (2, _) => message(&self.next_id("own"), ALICE, "from my phone"),
            (3, Some((root, _))) => thread(&self.next_id("ownth"), ALICE, &root),
            (4, Some((root, _))) => thread(&self.next_id("th"), other, &root),
            (5, Some((target, by))) => {
                let mut edit = message(&self.next_id("ed"), by, "* edited");
                edit["content"]["m.new_content"] = json!({ "msgtype": "m.text", "body": "edited" });
                edit["content"]["m.relates_to"] =
                    json!({ "rel_type": "m.replace", "event_id": target });
                edit
            }
            (6, Some((target, _))) => {
                let mut event = reaction(&self.next_id("r"), &target);
                event["sender"] = json!(other);
                event
            }
            (7, Some((target, _))) => {
                self.redacted.insert(target.clone());
                let id = self.next_id("x");
                json!({
                    "type": "m.room.redaction",
                    "sender": BOB,
                    "event_id": id,
                    "origin_server_ts": 10,
                    "redacts": target,
                    "content": { "redacts": target },
                })
            }
            (8, target) => {
                let id = self.next_id("c");
                let relation = match (target, dice.chance(25)) {
                    (Some((target, _)), true) => Some(("m.annotation", target)),
                    _ => None,
                };
                let relation = relation
                    .as_ref()
                    .map(|(kind, target)| (*kind, target.as_str()));
                cipher(&id, relation)
            }
            _ => {
                let id = self.next_id("t");
                message(&id, other, &format!("text {id}"))
            }
        }
    }

    /// One response with events for a room or two, and now and then a
    /// receipt of the user's from another device.
    async fn response(&mut self, dice: &mut Dice) -> Told {
        let mut rooms = self.rooms_to_write_in();
        if rooms.is_empty() {
            return Told::new();
        }
        if rooms.len() > 1 && dice.chance(60) {
            rooms.remove(dice.below(rooms.len()));
        }
        let ciphers = self.held.is_none();
        let mut timelines: BTreeMap<&'static str, Vec<Value>> = BTreeMap::new();
        let mut withdrawn: BTreeMap<&'static str, Vec<String>> = BTreeMap::new();
        for room in rooms {
            for _ in 0..=dice.below(3) {
                let event = self.draw_event(dice, room, ciphers);
                if let Some(target) = event["redacts"].as_str() {
                    let events = self.events.get(room);
                    let by = events
                        .and_then(|events| events.iter().find(|(id, _)| id == target))
                        .map(|(_, by)| *by);
                    if by != Some(ALICE) {
                        withdrawn.entry(room).or_default().push(target.to_owned());
                    }
                }
                timelines.entry(room).or_default().push(event);
            }
        }
        let mut receipts = serde_json::Map::new();
        for (room, timeline) in &timelines {
            if !dice.chance(25) {
                continue;
            }
            let fresh = timeline
                .iter()
                .filter_map(|event| event["event_id"].as_str());
            let mut readable: Vec<String> = fresh.map(str::to_owned).collect();
            let stored = self.events.get(room).into_iter().flatten();
            readable.extend(stored.map(|(id, _)| id.clone()));
            if let Some(read) = dice.pick(&readable) {
                receipts.insert(
                    (*room).to_owned(),
                    json!({
                        "type": "m.receipt",
                        "content": { read: { "m.read": { ALICE: { "ts": 1 } } } },
                    }),
                );
            }
        }
        self.note(format!(
            "response {timelines:?} with receipts {:?}",
            receipts.keys().collect::<Vec<_>>()
        ));
        let waits: BTreeMap<&'static str, Vec<String>> = timelines
            .iter()
            .map(|(room, timeline)| {
                let ciphers = timeline
                    .iter()
                    .filter(|event| event["type"] == "m.room.encrypted");
                let ids = ciphers.filter_map(|event| event["event_id"].as_str());
                (*room, ids.map(str::to_owned).collect::<Vec<_>>())
            })
            .filter(|(_, waiting)| !waiting.is_empty())
            .collect();
        if !waits.is_empty() {
            self.held = Some((pause::arm(KEYS_WAITED), waits.clone()));
        }
        let mut body = serde_json::Map::new();
        for (room, timeline) in &timelines {
            let mut sent = Vec::new();
            for event in timeline {
                sent.push(match event["type"] == "m.room.encrypted" {
                    true => self.encrypted(event).await,
                    false => event.clone(),
                });
            }
            body.insert((*room).to_owned(), json!({ "timeline": sent }));
        }
        let extensions = json!({ "receipts": { "rooms": receipts } });
        self.live
            .app
            .sync_response(Value::Object(body), extensions)
            .await;

        let mut told = Told::new();
        for (room, timeline) in timelines {
            for target in withdrawn.remove(room).unwrap_or_default() {
                if let Some(watched) = self.watched.get_mut(room) {
                    watched.asked.retain(|(id, _)| *id != target);
                    if watched
                        .standing
                        .as_ref()
                        .is_some_and(|(id, _)| *id == target)
                    {
                        watched.standing = None;
                    }
                }
                told.push(("withdraw".to_owned(), target));
            }
            let waiting = waits.get(room).cloned().unwrap_or_default();
            let watched = self.watched.entry(room).or_default();
            for event in &timeline {
                let id = event["event_id"].as_str().unwrap_or_default().to_owned();
                let sender = match event["sender"].as_str() {
                    Some(ALICE) => ALICE,
                    Some(CAROL) => CAROL,
                    _ => BOB,
                };
                watched.asked.push((id.clone(), waiting.contains(&id)));
                if event["type"] == "m.room.encrypted" {
                    self.ciphers.push((room, id.clone()));
                }
                self.events.entry(room).or_default().push((id, sender));
            }
            while watched.asked.len() > ASKED_AT_A_TIME {
                let (dropped, _) = watched.asked.remove(0);
                self.reasons.insert(dropped, Reason::PassedOver);
            }
            self.look(room, &mut told).await;
        }
        told
    }

    /// `placeholder` as Bob's device sends it. It is encrypted for the one
    /// room the device has a session of, which is as good as any: the
    /// session never reaches Alice.
    async fn encrypted(&self, placeholder: &Value) -> Value {
        let mut clear = placeholder.clone();
        clear["type"] = json!("m.room.message");
        let mut encrypted = self.sender.encrypted_as(&clear).await;
        encrypted["event_id"] = placeholder["event_id"].clone();
        encrypted
    }

    /// The wait for the keys of the response that is held ends.
    async fn wait_over(&mut self) -> Told {
        let Some((waited, waits)) = self.held.take() else {
            return Told::new();
        };
        self.note(format!("the wait is over for {waits:?}"));
        waited.release();
        self.session().timelines.settled().await;
        let mut told = Told::new();
        for (room, ids) in waits {
            let Some(watched) = self.watched.get_mut(room) else {
                continue;
            };
            for (id, waits) in &mut watched.asked {
                *waits &= !ids.contains(id);
            }
            self.look(room, &mut told).await;
        }
        told
    }

    /// A key arrives and its event reads as whatever the dice give.
    async fn decrypt(&mut self, dice: &mut Dice) -> Told {
        if self.ciphers.is_empty() {
            return Told::new();
        }
        let (room, id) = self.ciphers.remove(dice.below(self.ciphers.len()));
        let session = self.session();
        let (Ok(room_id), Ok(event_id)) = (
            ruma::RoomId::parse(room),
            ruma::OwnedEventId::try_from(id.as_str()),
        ) else {
            panic!("{room} {id}");
        };
        let stored = session
            .store
            .read({
                let room_id = room_id.clone();
                move |tx| tx.event(&room_id, &event_id)
            })
            .await;
        let Ok(Some(stored)) = stored else {
            self.fail(format!("{id} is not stored: {stored:?}"));
        };
        let target = self.an_event_of(dice, room);
        let (event_type, content) = match (
            stored.rel_type.is_some(),
            dice.weighted(&[50, 30]),
            target,
        ) {
            (true, _, Some((target, _))) => (
                "m.reaction",
                json!({ "m.relates_to": {
                    "rel_type": "m.annotation", "event_id": target, "key": "+",
                } }),
            ),
            (false, 1, _) => (
                "m.room.message",
                json!({ "msgtype": "m.text", "body": "hey", "m.mentions": { "user_ids": [ALICE] } }),
            ),
            _ => (
                "m.room.message",
                json!({ "msgtype": "m.text", "body": "secret" }),
            ),
        };
        self.note(format!("{id} of {room} decrypts to {event_type} {content}"));
        let clear = event(BOB, &id, event_type, content);
        let Ok(clear) = ruma::serde::Raw::new(&clear) else {
            panic!("{clear}");
        };
        let clear = with_decrypted(&stored, clear.cast_unchecked(), Vec::new());
        let kept = session.timelines.decrypt_as(&room_id, clear).await;
        if let Err(error) = kept {
            self.fail(format!("storing {id} decrypted failed: {error}"));
        }
        let mut told = Told::new();
        // A redaction that overtook the key leaves the event as it is.
        if self.redacted.contains(&id) {
            return told;
        }
        let Some(watched) = self.watched.get(room) else {
            return told;
        };
        if watched.asked.iter().any(|(asked, _)| *asked == id) {
            self.look(room, &mut told).await;
        }
        let stands = self.watched.get(room).is_some_and(|watched| {
            let standing = watched.standing.as_ref();
            standing.is_some_and(|(standing, _)| *standing == id)
        });
        if stands {
            self.look_again(room, &mut told).await;
        }
        told
    }

    /// Something that tells of nothing by itself.
    async fn quiet_step(&mut self, dice: &mut Dice) {
        let rooms = self.rooms_to_write_in();
        let room = dice.pick(&rooms).unwrap_or(ROOM);
        let steady_kinds = 2;
        let kind = match self.steady {
            true => dice.below(steady_kinds),
            false => dice.below(8),
        };
        match (kind, self.an_event_of(dice, room)) {
            (0, Some((read, _))) => {
                self.note(format!(
                    "a receipt for {read} of {room} from another device"
                ));
                let receipt = json!({ "receipts": { "rooms": { room: {
                    "type": "m.receipt",
                    "content": { read: { "m.read": { ALICE: { "ts": 1 } } } },
                } } } });
                self.live.app.sync_response(json!({}), receipt).await;
            }
            (1, Some((read, _))) => {
                self.note(format!("{read} of {room} is read here"));
                let (Ok(room_id), Ok(event_id)) = (
                    ruma::RoomId::parse(room),
                    ruma::OwnedEventId::try_from(read.as_str()),
                ) else {
                    panic!("{room} {read}");
                };
                let session = self.session();
                let read = session.rooms.mark_read_locally(&room_id, event_id);
                if let Err(error) = read.await {
                    self.fail(format!("reading failed: {error}"));
                }
            }
            (2, _) => {
                if !self.muted.remove(room) {
                    self.muted.insert(room);
                }
                self.note(format!("muted are {:?}", self.muted));
                let rules = json!({ "account_data": { "global": [self.rules()] } });
                self.live.app.sync_response(json!({}), rules).await;
            }
            (3, _) => {
                if !self.mentions_only.remove(room) {
                    self.mentions_only.insert(room);
                }
                self.note(format!("set to mentions only are {:?}", self.mentions_only));
                let rules = json!({ "account_data": { "global": [self.rules()] } });
                self.live.app.sync_response(json!({}), rules).await;
            }
            (4, _) => {
                self.switches = NotificationSwitches {
                    enabled: dice.chance(70),
                    mentions_only: dice.chance(40),
                };
                self.note(format!("the switches are {:?}", self.switches));
                let settings = self.live.app.manager.settings();
                settings.set_notification_switches(self.switches);
            }
            (5, _) => {
                self.carol_ignored = !self.carol_ignored;
                self.note(format!("carol is ignored: {}", self.carol_ignored));
                let ignored = match self.carol_ignored {
                    true => json!({ CAROL: {} }),
                    false => json!({}),
                };
                let ignored = json!({ "account_data": { "global": [{
                    "type": "m.ignored_user_list",
                    "content": { "ignored_users": ignored },
                }] } });
                self.live.app.sync_response(json!({}), ignored).await;
            }
            (6, _) if self.joined.contains(OTHER) && self.joined.len() > 1 => {
                self.note(format!("the user leaves {OTHER}"));
                self.joined.remove(OTHER);
                let left = member(ALICE, "leave", None);
                self.live
                    .app
                    .sync_rooms(json!({ OTHER: { "required_state": [left] } }))
                    .await;
            }
            (7, _) if !self.joined.contains(NEW) => {
                self.note(format!("the user follows {ROOM} to {NEW}"));
                self.joined.insert(NEW);
                self.outdated.insert(ROOM);
                let tombstone = json!({ "body": "moved", "replacement_room": NEW });
                self.live.app.sync_rooms(json!({
                    ROOM: { "required_state": [state_event("m.room.tombstone", "", tombstone)] },
                    NEW: room_with(Vec::new()),
                }))
                .await;
            }
            _ => {}
        }
    }

    /// Waits until the telling has looked at everything that came so far.
    async fn all_looked_at(&mut self) {
        self.marks += 1;
        let looked = pause::arm_of(LOOKED, MARKS.to_owned());
        let mark = message(&format!("$imark{}", self.marks), CAROL, "mark");
        self.live.receive_in(MARKS, vec![mark]).await;
        looked.until_arrived().await;
        looked.release();
    }

    /// Holds what was told of since the last check to `expected`, and to
    /// what must hold of it whatever was expected.
    async fn check(&mut self, expected: Told) {
        self.all_looked_at().await;
        let heard = self.live.app.heard.named("notification");
        let news: Vec<&Value> = heard[self.heard..]
            .iter()
            .filter(|news| news["notification"]["roomId"] != MARKS)
            .collect();
        let field = |value: &Value| value.as_str().unwrap_or_default().to_owned();
        let told: Told = news
            .iter()
            .map(|news| {
                (
                    field(&news["action"]),
                    field(&news["notification"]["eventId"]),
                )
            })
            .collect();
        if told != expected {
            self.fail(format!(
                "told of {told:?} where {expected:?} was to be told of"
            ));
        }
        for news in &news {
            let id = field(&news["notification"]["eventId"]);
            let room = field(&news["notification"]["roomId"]);
            let room = [ROOM, OTHER, NEW].into_iter().find(|known| *known == room);
            let Some(room) = room else {
                self.fail(format!("told of {id} in a room nobody wrote in"));
            };
            let action = field(&news["action"]);
            if action == "withdraw" {
                continue;
            }
            let unread = self.unread(room).await.unwrap_or_default();
            let Some(event) = unread.iter().find(|unread| unread.id == id) else {
                self.fail(format!("{action} of {id}, which is read or gone"));
            };
            if !self.qualifies(event) || self.outdated.contains(room) {
                self.fail(format!(
                    "{action} of {id}, which is nothing to tell of: {event:?}"
                ));
            }
            if action == "tell" && !self.told.insert(id.clone()) {
                self.fail(format!("{id} was told of twice"));
            }
        }
        self.heard = heard.len();
        for room in self.rooms_to_write_in() {
            self.walk_agrees_with_the_counts(room).await;
        }
    }

    /// What the walk hands out event by event adds up to the counts the room
    /// list shows, so that a room whose badge counts an event is one whose
    /// event can be told of, and the other way around.
    async fn walk_agrees_with_the_counts(&self, room: &'static str) {
        let Ok(room_id) = ruma::RoomId::parse(room) else {
            panic!("{room}");
        };
        let session = self.session();
        let stored = session.store.read(move |tx| tx.room(&room_id));
        let Ok(Some(stored)) = stored.await else {
            self.fail(format!("{room} is not stored"));
        };
        let unread = self.unread(room).await.unwrap_or_default();
        let notifying = unread.iter().filter(|unread| unread.notifies).count() as u64;
        let highlighting = unread.iter().filter(|unread| unread.highlights).count() as u64;
        let counted = (stored.notification_count, stored.highlight_count);
        if (notifying, highlighting) != counted {
            self.fail(format!(
                "the walk of {room} has {notifying} events notify and {highlighting} highlight, \
                 and the room counts {counted:?}"
            ));
        }
    }

    async fn step(&mut self, dice: &mut Dice) {
        let told = match dice.weighted(&[40, 16, 10, 24]) {
            0 => self.response(dice).await,
            1 => self.decrypt(dice).await,
            2 => self.wait_over().await,
            _ => {
                self.quiet_step(dice).await;
                Told::new()
            }
        };
        self.check(told).await;
    }

    /// Lets every key arrive, and holds each room to having told of its
    /// newest unread event that notifies.
    async fn finish(&mut self, dice: &mut Dice) {
        let told = self.wait_over().await;
        self.check(told).await;
        while !self.ciphers.is_empty() {
            let told = self.decrypt(dice).await;
            self.check(told).await;
        }
        for room in self.rooms_to_write_in() {
            if self.outdated.contains(room) {
                continue;
            }
            let unread = self.unread(room).await.unwrap_or_default();
            let Some(newest) = unread.iter().find(|unread| self.qualifies(unread)) else {
                continue;
            };
            if self.told.contains(&newest.id) {
                continue;
            }
            let reason = self.reasons.get(&newest.id).copied();
            let holds = matches!(
                (reason, self.steady),
                (Some(Reason::Superseded), _) | (Some(Reason::PassedOver | Reason::NotNews), false)
            );
            if !holds {
                self.fail(format!(
                    "{} of {room} is unread and notifies, and was never told of: {reason:?}",
                    newest.id
                ));
            }
        }
    }
}

async fn run(seeds: std::ops::Range<u64>, steady: bool) {
    for seed in seeds {
        let mut dice = Dice(seed);
        let mut world = World::new(seed, steady).await;
        for _ in 0..STEPS {
            world.step(&mut dice).await;
        }
        world.finish(&mut dice).await;
    }
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "takes the seeds named in METEOR_TELLING_SEEDS, as FROM..TO"]
async fn more_seeds_tell_of_what_the_unread_walk_says_is_news() {
    let seeds = std::env::var("METEOR_TELLING_SEEDS").unwrap_or_default();
    let Some((Ok(from), Ok(to))) = seeds
        .split_once("..")
        .map(|(from, to)| (from.parse::<u64>(), to.parse::<u64>()))
    else {
        panic!("METEOR_TELLING_SEEDS is not FROM..TO");
    };
    run(from..to, false).await;
    run(from..to, true).await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn steps_in_any_order_tell_of_what_the_unread_walk_says_is_news_1() {
    run(0..1, false).await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn steps_in_any_order_tell_of_what_the_unread_walk_says_is_news_2() {
    run(1..2, false).await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn steps_in_any_order_tell_of_what_the_unread_walk_says_is_news_3() {
    run(2..3, false).await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn steps_in_any_order_tell_of_what_the_unread_walk_says_is_news_4() {
    run(3..4, false).await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn steps_in_any_order_tell_of_what_the_unread_walk_says_is_news_5() {
    run(4..5, false).await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn steps_in_any_order_tell_of_what_the_unread_walk_says_is_news_6() {
    run(5..6, false).await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn steps_in_any_order_tell_of_what_the_unread_walk_says_is_news_7() {
    run(6..7, false).await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn steps_in_any_order_tell_of_what_the_unread_walk_says_is_news_8() {
    run(7..8, false).await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn steps_in_any_order_tell_of_what_the_unread_walk_says_is_news_9() {
    run(8..9, false).await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn steps_in_any_order_tell_of_what_the_unread_walk_says_is_news_10() {
    run(9..10, false).await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn steps_in_any_order_tell_of_what_the_unread_walk_says_is_news_11() {
    run(10..11, false).await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn steps_in_any_order_tell_of_what_the_unread_walk_says_is_news_12() {
    run(11..12, false).await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn with_rules_and_switches_left_alone_no_room_misses_its_newest_unread_event_1() {
    run(100..101, true).await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn with_rules_and_switches_left_alone_no_room_misses_its_newest_unread_event_2() {
    run(101..102, true).await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn with_rules_and_switches_left_alone_no_room_misses_its_newest_unread_event_3() {
    run(102..103, true).await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn with_rules_and_switches_left_alone_no_room_misses_its_newest_unread_event_4() {
    run(103..104, true).await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn with_rules_and_switches_left_alone_no_room_misses_its_newest_unread_event_5() {
    run(104..105, true).await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn with_rules_and_switches_left_alone_no_room_misses_its_newest_unread_event_6() {
    run(105..106, true).await;
}
