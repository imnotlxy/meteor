//! Everything that changes what the desktop shows, in orders nobody wrote
//! down: each test takes the desktop through runs of steps drawn from seeds,
//! against a notification server on a bus of its own, and after every step
//! holds what the server was sent to what it may show.
//!
//! The steps are what sync tells of (with the account's answers held back
//! or not), the room read elsewhere and Dart closing it, a message
//! redacted, the app coming to front with a room open or going away, the
//! account changing, the user closing a notification or replying from it, a
//! call shown and taken back, and the server holding its answers back. What
//! is issued takes its turn then, and starts as a task of its own at a step
//! drawn later, as commands and the tasks of events may start in any order.
//!
//! After every step:
//!
//! - a line the server is sent is one it showed in that notification
//!   before, or of an event that stands unread by then and that no
//!   redaction took back before; and no line the user closed comes back;
//! - in the end, once everything started and was answered, the server shows
//!   only unread lines that are still to be shown, none of the room open in
//!   front, what the desktop holds as shown, the calls whose latest word was
//!   to show them, and Rust goes by the presence Dart said last.
//!
//! A run is the same every time: the steps come from the seed alone, and
//! nothing here reads a clock. A failure names its seed and lists the steps
//! that led to it.

use super::{Desktop, Issued, Knows, OwnLine, Presence, Shell};
use futures_util::{FutureExt, future::BoxFuture};
use meteor_dbus::{
    CallLabels, NotifiedCall,
    server::{Event, Notifications, RoomLabels},
    testing::{FakeServer, Gate, Logged, TestBus},
};
use meteor_dto::{
    AccountId, HubError, NotificationActionData, NotificationNewsData, PushNotificationData,
    PushNotificationStatus,
};
use std::{
    collections::{BTreeMap, BTreeSet, HashMap},
    sync::{Arc, Mutex, MutexGuard, PoisonError},
};
use tokio::task::JoinHandle;

const ROOMS: [&str; 2] = ["!r0:localhost", "!r1:localhost"];
const CALLS: [&str; 2] = ["c0", "c1"];
const STEPS: usize = 80;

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
        usize::try_from(self.roll() % u64::try_from(limit.max(1)).unwrap_or(1)).unwrap_or(0)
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

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

fn labels() -> RoomLabels {
    RoomLabels {
        open: "Open".to_owned(),
        mark_read: "Mark as read".to_owned(),
        reply: "Reply".to_owned(),
        reply_placeholder: "Write a reply".to_owned(),
    }
}

/// The room an event of the test is of: its ID names it.
fn room_of(event_id: &str) -> Option<&'static str> {
    ROOMS
        .iter()
        .find(|room| event_id.starts_with(&event_prefix(room)))
        .copied()
}

fn event_prefix(room_id: &str) -> String {
    format!(
        "${}e",
        room_id
            .trim_start_matches('!')
            .split(':')
            .next()
            .unwrap_or("")
    )
}

fn content(event_id: &str, millis: i64) -> PushNotificationData {
    let room_id = room_of(event_id).unwrap_or(ROOMS[0]);
    let mut data = PushNotificationData::empty(PushNotificationStatus::Event, room_id, event_id);
    data.title = Some(room_id.to_owned());
    // The line is the event's ID, so that the server's lines name events.
    data.body = Some(event_id.to_owned());
    data.sender_id = Some("@ann:localhost".to_owned());
    data.timestamp_millis = Some(millis);
    data.room_avatar_url = Some(format!("mxc://localhost/{room_id}"));
    data
}

/// What the account's store says, as the test has it, with the answers a
/// step holds back.
#[derive(Default)]
struct Store {
    unread: BTreeMap<String, i64>,
    held_standing: HashMap<String, Gate>,
    held_pictures: HashMap<String, Gate>,
    told: BTreeSet<String>,
}

struct Account {
    shell: Arc<Shell>,
    store: Mutex<Store>,
}

impl Knows for Account {
    fn account_id(&self) -> Option<String> {
        Some("account".to_owned())
    }

    fn standing<'a>(
        &'a self,
        room_id: &'a str,
        event_id: &'a str,
    ) -> BoxFuture<'a, Result<PushNotificationData, HubError>> {
        async move {
            let held = lock(&self.store).held_standing.get(event_id).cloned();
            if let Some(held) = held {
                held.cancelled().await;
            }
            let millis = lock(&self.store).unread.get(event_id).copied();
            Ok(match millis {
                Some(millis) => content(event_id, millis),
                None => PushNotificationData::empty(
                    PushNotificationStatus::FilteredOut,
                    room_id,
                    event_id,
                ),
            })
        }
        .boxed()
    }

    fn may_show(&self, room_id: &str, _is_mention: bool) -> bool {
        self.shell.presence().allows(room_id)
    }

    fn picture<'a>(&'a self, avatar_url: &'a str) -> BoxFuture<'a, Option<String>> {
        async move {
            let room_id = avatar_url.trim_start_matches("mxc://localhost/");
            let held = lock(&self.store).held_pictures.get(room_id).cloned();
            if let Some(held) = held {
                held.cancelled().await;
            }
            None
        }
        .boxed()
    }

    fn is_first_to_tell<'a>(&'a self, _room_id: &'a str, event_id: &'a str) -> BoxFuture<'a, bool> {
        let first = lock(&self.store).told.insert(event_id.to_owned());
        async move { first }.boxed()
    }
}

/// Something issued: its turn is taken, and it starts as a task of its own
/// when a step says so.
struct Issue {
    what: String,
    run: BoxFuture<'static, ()>,
}

struct Running {
    what: String,
    task: JoinHandle<()>,
    /// The line it takes back, once done.
    withdraws: Option<String>,
}

struct World {
    seed: u64,
    dice: Dice,
    _bus: TestBus,
    server: FakeServer,
    notifications: Arc<Notifications>,
    shell: Arc<Shell>,
    account: Arc<Account>,
    issued: Vec<(Issue, Option<String>)>,
    running: Vec<Running>,
    events: u32,
    replies: u32,
    held_replies: Option<Gate>,
    /// Taken back by a redaction that is done by now.
    withdrawn: BTreeSet<String>,
    /// Closed by the user.
    dismissed: BTreeSet<String>,
    /// What Dart said last.
    presence: (bool, Option<&'static str>),
    /// Each call, by whether its latest word was to show it.
    calls: BTreeMap<&'static str, bool>,
    /// How much of the server's log was held to the invariants.
    checked: usize,
    steps: Vec<String>,
}

fn presence(in_front: bool, open_room_id: Option<&str>) -> Presence {
    Presence {
        shows: true,
        in_front,
        open_room_id: open_room_id.map(str::to_owned),
        notifies_in_front: true,
        alerted_calls: Vec::new(),
        labels: Some(labels()),
    }
}

/// What the server shows by now, by notification: its lines.
fn shown(log: &[Logged]) -> BTreeMap<u32, Vec<String>> {
    shown_with_titles(log)
        .into_iter()
        .map(|(id, (_, lines))| (id, lines))
        .collect()
}

/// What the server shows by now, by notification: its title, which is the
/// room's ID for a room's, and its lines.
fn shown_with_titles(log: &[Logged]) -> BTreeMap<u32, (String, Vec<String>)> {
    let mut shown = BTreeMap::new();
    for logged in log {
        match logged {
            Logged::Notify {
                id, summary, body, ..
            } => {
                let lines = body.split('\n').map(str::to_owned).collect();
                shown.insert(*id, (summary.clone(), lines));
            }
            Logged::Close(id) | Logged::Dismissed(id) => {
                shown.remove(id);
            }
        }
    }
    shown
}

impl World {
    async fn new(name: &str, seed: u64) -> Self {
        let bus = TestBus::start(name);
        let server = FakeServer::start(&bus).await;
        let (notifications, mut events) = Notifications::new(bus.bus(), None);
        let notifications = Arc::new(notifications);
        notifications.start().await;
        let shell = Arc::new(Shell::over(Desktop::over(Arc::clone(&notifications), None)));
        let rooms = match shell.started() {
            Ok(desktop) => Arc::clone(&desktop.rooms),
            Err(error) => panic!("no desktop: {}", error.message),
        };
        // What the user does, as `desktop::pass_on` takes it in.
        tokio::spawn(async move {
            while let Some(event) = events.recv().await {
                if let Event::Dismissed { room_id } = event {
                    rooms.dismissed(&room_id);
                }
            }
        });
        let _ = shell
            .set_presence(presence(false, None), Issued::now())
            .await;
        let account = Arc::new(Account {
            shell: Arc::clone(&shell),
            store: Mutex::default(),
        });
        Self {
            seed,
            dice: Dice(seed),
            _bus: bus,
            server,
            notifications,
            shell,
            account,
            issued: Vec::new(),
            running: Vec::new(),
            events: 0,
            replies: 0,
            held_replies: None,
            withdrawn: BTreeSet::new(),
            dismissed: BTreeSet::new(),
            presence: (false, None),
            calls: BTreeMap::new(),
            checked: 0,
            steps: Vec::new(),
        }
    }

    fn fail(&self, what: &str) -> ! {
        panic!(
            "seed {}: {what}\nsteps:\n  {}\nserver:\n  {:?}",
            self.seed,
            self.steps.join("\n  "),
            self.server.log()
        );
    }

    fn rooms(&self) -> Arc<super::Rooms> {
        match self.shell.started() {
            Ok(desktop) => Arc::clone(&desktop.rooms),
            Err(error) => panic!("no desktop: {}", error.message),
        }
    }

    /// Takes the turn of `run` now; it starts at once, or at a later step.
    fn issue(&mut self, what: String, run: BoxFuture<'static, ()>, withdraws: Option<String>) {
        let issue = Issue { what, run };
        if self.dice.chance(80) {
            self.start(issue, withdraws);
        } else {
            self.issued.push((issue, withdraws));
        }
    }

    fn start(&mut self, issue: Issue, withdraws: Option<String>) {
        self.running.push(Running {
            what: issue.what,
            task: tokio::spawn(issue.run),
            withdraws,
        });
    }

    fn tell(&mut self, action: NotificationActionData, event_id: &str, millis: i64) {
        let news = NotificationNewsData {
            action,
            notification: content(event_id, millis),
        };
        let (shell, account) = (Arc::clone(&self.shell), Arc::clone(&self.account));
        let issued = Issued::after_dart();
        let run = async move {
            let id = AccountId::new("account");
            shell.tell(account.as_ref(), &id, &news, issued).await;
        }
        .boxed();
        let withdraws = (action == NotificationActionData::Withdraw).then(|| event_id.to_owned());
        self.issue(format!("{action:?} {event_id}"), run, withdraws);
    }

    fn close(&mut self, room_id: &'static str) {
        let rooms = self.rooms();
        let issued = Issued::after_dart();
        let run = async move { rooms.close(room_id, issued).await }.boxed();
        self.issue(format!("close {room_id}"), run, None);
    }

    fn set_presence(&mut self, in_front: bool, open: Option<&'static str>) {
        self.presence = (in_front, open);
        let shell = Arc::clone(&self.shell);
        let issued = Issued::after_dart();
        let run = async move {
            let _ = shell.set_presence(presence(in_front, open), issued).await;
        }
        .boxed();
        self.issue(
            format!("presence front={in_front} open={open:?}"),
            run,
            None,
        );
    }

    fn call(&mut self, call_id: &'static str, shows: bool) {
        self.calls.insert(call_id, shows);
        let shell = Arc::clone(&self.shell);
        let issued = Issued::after_dart();
        let run = async move {
            if shows {
                let call = NotifiedCall {
                    account_id: Some("account".to_owned()),
                    room_id: ROOMS[0].to_owned(),
                    call_id: call_id.to_owned(),
                };
                let labels = CallLabels {
                    open: "Open".to_owned(),
                    answer: "Answer".to_owned(),
                    decline: "Decline".to_owned(),
                };
                let body = format!("call:{call_id}");
                let _ = shell
                    .show_call(call, "Bob", &body, labels, true, issued)
                    .await;
            } else {
                let _ = shell.close_call(call_id, issued).await;
            }
        }
        .boxed();
        self.issue(format!("call {call_id} shows={shows}"), run, None);
    }

    fn unread_of(&self, room_id: &str) -> Vec<String> {
        let prefix = event_prefix(room_id);
        lock(&self.account.store)
            .unread
            .keys()
            .filter(|event_id| event_id.starts_with(&prefix))
            .cloned()
            .collect()
    }

    async fn step(&mut self) {
        let weights = [26, 9, 9, 7, 5, 7, 2, 5, 4, 6, 4, 5, 14];
        match self.dice.weighted(&weights) {
            0 => {
                let room_id = *self.dice.pick(&ROOMS).unwrap_or(&ROOMS[0]);
                self.events += 1;
                let event_id = format!("{}{}", event_prefix(room_id), self.events);
                let millis = i64::from(self.events);
                let mut store = lock(&self.account.store);
                store.unread.insert(event_id.clone(), millis);
                if self.dice.chance(30) {
                    store.held_standing.insert(event_id.clone(), Gate::new());
                }
                if self.dice.chance(30) {
                    store.held_pictures.entry(room_id.to_owned()).or_default();
                }
                drop(store);
                self.steps.push(format!("sync tells of {event_id}"));
                self.tell(NotificationActionData::Tell, &event_id, millis);
            }
            1 => {
                let held: Vec<String> = lock(&self.account.store)
                    .held_standing
                    .keys()
                    .cloned()
                    .collect();
                if let Some(event_id) = self.dice.pick(&held).cloned()
                    && let Some(gate) = lock(&self.account.store).held_standing.remove(&event_id)
                {
                    self.steps.push(format!("the store answers of {event_id}"));
                    gate.cancel();
                }
            }
            2 => {
                let held: Vec<String> = lock(&self.account.store)
                    .held_pictures
                    .keys()
                    .cloned()
                    .collect();
                if let Some(room_id) = self.dice.pick(&held).cloned()
                    && let Some(gate) = lock(&self.account.store).held_pictures.remove(&room_id)
                {
                    self.steps.push(format!("the picture of {room_id} comes"));
                    gate.cancel();
                }
            }
            3 => {
                let room_id = *self.dice.pick(&ROOMS).unwrap_or(&ROOMS[0]);
                let mut store = lock(&self.account.store);
                let prefix = event_prefix(room_id);
                store
                    .unread
                    .retain(|event_id, _| !event_id.starts_with(&prefix));
                drop(store);
                self.steps
                    .push(format!("{room_id} is read, and Dart closes it"));
                self.close(room_id);
            }
            4 => {
                let unread: Vec<String> = ROOMS
                    .iter()
                    .flat_map(|room_id| self.unread_of(room_id))
                    .collect();
                if let Some(event_id) = self.dice.pick(&unread).cloned() {
                    lock(&self.account.store).unread.remove(&event_id);
                    self.steps.push(format!("{event_id} is redacted"));
                    self.tell(NotificationActionData::Withdraw, &event_id, 0);
                }
            }
            5 => {
                let in_front = self.dice.chance(50);
                let open = match self.dice.chance(70) {
                    true => self.dice.pick(&ROOMS).copied(),
                    false => None,
                };
                self.steps
                    .push(format!("Dart says front={in_front} open={open:?}"));
                self.set_presence(in_front, open);
            }
            6 => {
                lock(&self.account.store).unread.clear();
                // The notifications of calls go along, as they did in Dart.
                self.calls.values_mut().for_each(|shows| *shows = false);
                self.steps.push("the account changes".to_owned());
                let rooms = self.rooms();
                let issued = Issued::after_dart();
                let run = async move { rooms.close_all(issued).await }.boxed();
                self.issue("close all".to_owned(), run, None);
            }
            7 => {
                let shown = shown(&self.server.log());
                let rooms: Vec<(u32, Vec<String>)> = shown
                    .into_iter()
                    .filter(|(_, lines)| !lines.iter().any(|line| line.starts_with("call:")))
                    .collect();
                // Only where the app knows what the server shows: it can't
                // know of a close of what it has no answer for yet.
                if self.held_replies.is_none()
                    && let Some((id, lines)) = self.dice.pick(&rooms).cloned()
                {
                    self.steps.push(format!("the user closes {id}"));
                    self.dismissed.extend(lines);
                    self.server.dismiss(id).await;
                }
            }
            8 => {
                let room_id = *self.dice.pick(&ROOMS).unwrap_or(&ROOMS[0]);
                self.replies += 1;
                let text = format!("me{}", self.replies);
                let rooms = self.rooms();
                let (target, conversation) = rooms.target_of(room_id);
                let issued = Issued::after_dart();
                self.steps
                    .push(format!("the user replies {text} in {room_id}"));
                let own = OwnLine {
                    account_id: target.account_id,
                    room_id: room_id.to_owned(),
                    conversation,
                    text,
                };
                let run = async move { rooms.add_own_line(own, labels(), issued).await }.boxed();
                self.issue(format!("reply in {room_id}"), run, None);
            }
            9 => {
                let call_id = *self.dice.pick(&CALLS).unwrap_or(&CALLS[0]);
                let shows = self.dice.chance(55);
                self.steps.push(format!(
                    "Dart {} {call_id}",
                    if shows { "shows" } else { "takes back" }
                ));
                self.call(call_id, shows);
            }
            10 => {
                if self.held_replies.is_none() {
                    self.steps.push("the server holds its answers".to_owned());
                    self.held_replies = Some(self.server.hold_replies());
                }
            }
            11 => {
                if let Some(gate) = self.held_replies.take() {
                    self.steps.push("the server answers".to_owned());
                    self.server.answer_at_once();
                    gate.cancel();
                }
            }
            _ => {
                if !self.issued.is_empty() {
                    let index = self.dice.below(self.issued.len());
                    let (issue, withdraws) = self.issued.remove(index);
                    self.steps.push(format!("starts: {}", issue.what));
                    self.start(issue, withdraws);
                }
            }
        }
    }

    /// Returns once nothing moves any more but what waits for the test.
    async fn settle(&mut self) {
        let mut quiet = 0;
        let mut seen = (usize::MAX, usize::MAX);
        for _ in 0..2000 {
            self.notifications.settled().await;
            self.notifications.reached_server().await;
            tokio::task::yield_now().await;
            let now = (
                self.server.log().len(),
                self.running
                    .iter()
                    .filter(|run| run.task.is_finished())
                    .count(),
            );
            // Whatever is on its way to the server is there, and waits only
            // for an answer the test holds back.
            let arrived = self.notifications.notifying() == self.server.unanswered()
                && self.notifications.closing() == 0;
            if now == seen && arrived {
                quiet += 1;
                if quiet == 3 {
                    break;
                }
            } else {
                quiet = 0;
                seen = now;
            }
        }
        let done: Vec<String> = self
            .running
            .iter()
            .filter(|run| run.task.is_finished())
            .filter_map(|run| run.withdraws.clone())
            .collect();
        self.withdrawn.extend(done);
    }

    /// What the server was sent since the last check, held to what it may
    /// show: `unread` as the store had it before the step or has it after.
    fn check_sent(
        &mut self,
        unread: &BTreeSet<String>,
        withdrawn: &BTreeSet<String>,
        shown_before: &BTreeMap<u32, Vec<String>>,
    ) {
        let log = self.server.log();
        let mut shown = shown_before.clone();
        for logged in log.iter().skip(self.checked) {
            match logged {
                Logged::Notify { id, body, .. } => {
                    let lines: Vec<String> = body.split('\n').map(str::to_owned).collect();
                    let before = shown.get(id).cloned().unwrap_or_default();
                    for line in &lines {
                        if room_of(line).is_none() {
                            continue;
                        }
                        if self.dismissed.contains(line) {
                            self.fail(&format!("{line}, which the user closed, came back in {id}"));
                        }
                        let carried = before.contains(line);
                        if !carried && (!unread.contains(line) || withdrawn.contains(line)) {
                            self.fail(&format!("{id} newly shows {line}, read or taken back"));
                        }
                    }
                    shown.insert(*id, lines);
                }
                Logged::Close(id) | Logged::Dismissed(id) => {
                    shown.remove(id);
                }
            }
        }
        self.checked = log.len();
    }

    async fn run(mut self) {
        for _ in 0..STEPS {
            let unread: BTreeSet<String> =
                lock(&self.account.store).unread.keys().cloned().collect();
            // Taken back by a redaction that was done before the step: one
            // done during it may have crossed what was on its way.
            let withdrawn = self.withdrawn.clone();
            let shown_before = shown(&self.server.log()[..self.checked]);
            self.step().await;
            self.settle().await;
            // What the step tells of is unread too.
            let mut unread = unread;
            unread.extend(lock(&self.account.store).unread.keys().cloned());
            self.check_sent(&unread, &withdrawn, &shown_before);
        }
        self.finish().await;
    }

    /// Lets everything start and be answered, and holds what the server shows
    /// in the end to what it is to show.
    async fn finish(&mut self) {
        self.steps
            .push("everything starts and is answered".to_owned());
        let unread: BTreeSet<String> = lock(&self.account.store).unread.keys().cloned().collect();
        let withdrawn = self.withdrawn.clone();
        let shown_before = shown(&self.server.log()[..self.checked]);
        while !self.issued.is_empty() {
            let (issue, withdraws) = self.issued.remove(0);
            self.start(issue, withdraws);
        }
        let gates: Vec<Gate> = {
            let mut store = lock(&self.account.store);
            let mut gates: Vec<Gate> = store.held_standing.drain().map(|(_, gate)| gate).collect();
            gates.extend(store.held_pictures.drain().map(|(_, gate)| gate));
            gates
        };
        gates.iter().for_each(Gate::cancel);
        if let Some(gate) = self.held_replies.take() {
            self.server.answer_at_once();
            gate.cancel();
        }
        for run in std::mem::take(&mut self.running) {
            if run.task.await.is_err() {
                self.fail(&format!("{} did not finish", run.what));
            }
            if let Some(event_id) = run.withdraws {
                self.withdrawn.insert(event_id);
            }
        }
        self.settle().await;
        self.check_sent(&unread, &withdrawn, &shown_before);

        let unread: BTreeSet<String> = lock(&self.account.store).unread.keys().cloned().collect();
        let titled = shown_with_titles(&self.server.log());
        let shown = shown(&self.server.log());
        let rooms = self.rooms();
        for room_id in ROOMS {
            let on_server: Vec<String> = titled
                .values()
                .filter(|(title, _)| title == room_id)
                .flat_map(|(_, lines)| lines.iter().cloned())
                .collect();
            for line in &on_server {
                if room_of(line).is_some()
                    && (!unread.contains(line) || self.withdrawn.contains(line))
                {
                    self.fail(&format!("{line} stays up, read or taken back"));
                }
            }
            if self.presence == (true, Some(room_id)) && !on_server.is_empty() {
                self.fail(&format!(
                    "{room_id} is open in front and has {on_server:?} up"
                ));
            }
            if rooms.shown_lines(room_id) != on_server {
                self.fail(&format!(
                    "{room_id} shows {on_server:?}, the desktop holds {:?} as shown",
                    rooms.shown_lines(room_id)
                ));
            }
        }
        let calls_up: BTreeSet<&str> = CALLS
            .iter()
            .filter(|call_id| {
                let body = format!("call:{call_id}");
                shown.values().any(|lines| lines.contains(&body))
            })
            .copied()
            .collect();
        let wanted: BTreeSet<&str> = self
            .calls
            .iter()
            .filter(|(_, shows)| **shows)
            .map(|(call_id, _)| *call_id)
            .collect();
        if calls_up != wanted {
            self.fail(&format!("the calls up are {calls_up:?}, not {wanted:?}"));
        }
        let said = self.shell.presence();
        if (said.in_front, said.open_room_id.as_deref()) != self.presence {
            self.fail(&format!(
                "Rust goes by front={} open={:?}, not by what Dart said last",
                said.in_front, said.open_room_id
            ));
        }
    }
}

async fn seeds(name: &str, from: u64, count: u64) {
    for seed in from..from + count {
        World::new(&format!("{name}-{seed}"), seed)
            .await
            .run()
            .await;
    }
}

#[tokio::test(crate = "meteor_net::testing::scoped")]
async fn in_the_order_of_the_first_seeds() {
    seeds("interleaved-a", 1, 40).await;
}

#[tokio::test(crate = "meteor_net::testing::scoped")]
async fn in_the_order_of_the_next_seeds() {
    seeds("interleaved-b", 1001, 40).await;
}

#[tokio::test(crate = "meteor_net::testing::scoped", flavor = "multi_thread")]
async fn with_the_tasks_on_several_threads() {
    seeds("interleaved-c", 2001, 40).await;
}
