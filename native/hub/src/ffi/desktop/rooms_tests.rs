// On a session bus `dbus-daemon` starts for each test, with a notification
// server that does as the test says (`meteor_dbus::testing`).

use super::{Ask, Issued, Knows, OwnLine, Rooms};
use crate::ffi::desktop::{Line, Message};
use futures_util::{FutureExt, future::BoxFuture};
use meteor_dbus::{
    server::{Event, Notifications, RoomLabels},
    testing::{FakeServer, Gate, Received, TestBus},
};
use meteor_dto::{
    DesktopShownData, ErrorCode, HubError, IncomingCallData, IncomingCallKindData,
    PushNotificationData, PushNotificationStatus,
};
use meteor_net::testing::ScratchDir;
use std::{
    collections::{HashMap, HashSet},
    path::PathBuf,
    sync::{
        Arc, Mutex, PoisonError,
        atomic::{AtomicBool, AtomicUsize, Ordering},
    },
};
use tokio::{sync::mpsc::UnboundedReceiver, task::JoinHandle};

const ROOM: &str = "!room:localhost";
const ROOM_URL: &str = "mxc://localhost/room";

fn labels() -> RoomLabels {
    RoomLabels {
        open: "Open".to_owned(),
        mark_read: "Mark as read".to_owned(),
        reply: "Reply".to_owned(),
        reply_placeholder: "Write a reply".to_owned(),
    }
}

/// What Rust says of an event, as `notify::standing` would.
fn content(event_id: &str, body: &str) -> PushNotificationData {
    let mut data = PushNotificationData::empty(PushNotificationStatus::Event, ROOM, event_id);
    data.title = Some("Room".to_owned());
    data.body = Some(format!("Ann: {body}"));
    data.text = Some(body.to_owned());
    data.sender_id = Some("@ann:localhost".to_owned());
    data.timestamp_millis = Some(5);
    data.room_avatar_url = Some(ROOM_URL.to_owned());
    data
}

fn read(event_id: &str) -> PushNotificationData {
    PushNotificationData::empty(PushNotificationStatus::FilteredOut, ROOM, event_id)
}

/// A message as Dart hands it on, for a show that does not ask Rust again.
fn message(event_id: Option<&str>, body: &str, millis: i64) -> Message {
    Message {
        account_id: None,
        room_id: ROOM.to_owned(),
        room_name: "Room".to_owned(),
        event_id: event_id.map(str::to_owned),
        avatar_url: None,
        avatar_path: None,
        sender_avatar_path: None,
        is_unreadable: false,
        line: Line {
            sender_id: Some("@ann:localhost".to_owned()),
            body: body.to_owned(),
            timestamp_millis: millis,
            event_id: event_id.map(str::to_owned),
        },
    }
}

/// The account a show asks, as a test has it answer.
#[derive(Default)]
struct FakeAccount {
    standing: Mutex<HashMap<String, Result<PushNotificationData, ErrorCode>>>,
    standing_gate: Mutex<Option<Gate>>,
    standing_asked: AtomicUsize,
    switched_off: AtomicBool,
    open_in_front: Mutex<Option<String>>,
    pictures: Mutex<HashMap<String, PathBuf>>,
    picture_gate: Mutex<Option<Gate>>,
    fetched: Mutex<Vec<String>>,
    told: Mutex<HashSet<String>>,
}

fn lock<T>(mutex: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

impl FakeAccount {
    fn stands(&self, event_id: &str, data: PushNotificationData) {
        lock(&self.standing).insert(event_id.to_owned(), Ok(data));
    }

    fn cannot_say(&self, event_id: &str) {
        lock(&self.standing).insert(event_id.to_owned(), Err(ErrorCode::SessionEnded));
    }

    fn hold_standing(&self) -> Gate {
        let gate = Gate::new();
        *lock(&self.standing_gate) = Some(gate.clone());
        gate
    }

    fn hold_pictures(&self) -> Gate {
        let gate = Gate::new();
        *lock(&self.picture_gate) = Some(gate.clone());
        gate
    }

    fn mark_told(&self, event_id: &str) {
        lock(&self.told).insert(event_id.to_owned());
    }
}

impl Knows for FakeAccount {
    fn account_id(&self) -> Option<String> {
        Some("account".to_owned())
    }

    fn standing<'a>(
        &'a self,
        _room_id: &'a str,
        event_id: &'a str,
    ) -> BoxFuture<'a, Result<PushNotificationData, HubError>> {
        async move {
            self.standing_asked.fetch_add(1, Ordering::SeqCst);
            let gate = lock(&self.standing_gate).clone();
            if let Some(gate) = gate {
                gate.cancelled().await;
            }
            match lock(&self.standing).get(event_id) {
                Some(Ok(data)) => Ok(data.clone()),
                Some(Err(code)) => Err(HubError::new(*code, "can't say")),
                None => Ok(read(event_id)),
            }
        }
        .boxed()
    }

    fn may_show(&self, room_id: &str, _is_mention: bool) -> bool {
        !self.switched_off.load(Ordering::SeqCst)
            && lock(&self.open_in_front).as_deref() != Some(room_id)
    }

    fn picture<'a>(&'a self, avatar_url: &'a str) -> BoxFuture<'a, Option<String>> {
        async move {
            lock(&self.fetched).push(avatar_url.to_owned());
            let gate = lock(&self.picture_gate).clone();
            if let Some(gate) = gate {
                gate.cancelled().await;
            }
            lock(&self.pictures)
                .get(avatar_url)
                .map(|path| path.display().to_string())
        }
        .boxed()
    }

    fn is_first_to_tell<'a>(&'a self, _room_id: &'a str, event_id: &'a str) -> BoxFuture<'a, bool> {
        let first = lock(&self.told).insert(event_id.to_owned());
        async move { first }.boxed()
    }
}

/// A PNG of `width` pixels square in `dir`.
fn png(dir: &ScratchDir, name: &str, width: u32) -> PathBuf {
    let path = dir.join(name);
    let image = image::RgbaImage::from_pixel(width, width, image::Rgba([200, 30, 60, 255]));
    if let Err(error) = image.save_with_format(&path, image::ImageFormat::Png) {
        panic!("no picture: {error}");
    }
    path
}

struct Rig {
    _bus: TestBus,
    server: FakeServer,
    account: Arc<FakeAccount>,
    notifications: Arc<Notifications>,
    events: UnboundedReceiver<Event>,
    rooms: Arc<Rooms>,
    dir: ScratchDir,
}

impl Rig {
    async fn set_up(name: &str) -> Self {
        let bus = TestBus::start(name);
        let server = FakeServer::start(&bus).await;
        let (notifications, events) = Notifications::new(bus.bus(), None);
        let notifications = Arc::new(notifications);
        notifications.start().await;
        let rooms = Arc::new(Rooms::new(Arc::clone(&notifications)));
        Self {
            _bus: bus,
            server,
            account: Arc::default(),
            notifications,
            events,
            rooms,
            dir: meteor_net::testing::scratch_dir(name),
        }
    }

    fn told(&self, event_id: &str) -> JoinHandle<Result<DesktopShownData, HubError>> {
        let (rooms, account) = (Arc::clone(&self.rooms), Arc::clone(&self.account));
        let ask = Ask {
            room_id: ROOM.to_owned(),
            event_id: Some(event_id.to_owned()),
            message: None,
            standing: Some(vec![IncomingCallKindData::Ring]),
            in_place_of_withdrawn: false,
            labels: labels(),
        };
        tokio::spawn(async move { rooms.show(account.as_ref(), ask, Issued::now()).await })
    }

    async fn show(&self, message: Message) -> DesktopShownData {
        let ask = Ask {
            room_id: message.room_id.clone(),
            event_id: message.event_id.clone(),
            message: Some(message),
            standing: None,
            in_place_of_withdrawn: false,
            labels: labels(),
        };
        match self
            .rooms
            .show(self.account.as_ref(), ask, Issued::now())
            .await
        {
            Ok(shown) => shown,
            Err(error) => panic!("not shown: {}", error.message),
        }
    }

    async fn replace(&self, message: Message) {
        self.rooms.replace(&message, labels(), Issued::now()).await;
    }

    async fn withdraw(&self, message: &Message) {
        self.rooms
            .withdraw(ROOM, &message.line, labels(), Issued::now())
            .await;
    }

    /// What the user wrote from the room's notification, as Dart hands it
    /// on with the conversation the reply event named.
    async fn add_own_line(&self, text: &str, conversation: Option<u64>) {
        let own = OwnLine {
            account_id: Some("account".to_owned()),
            room_id: ROOM.to_owned(),
            conversation,
            text: text.to_owned(),
        };
        self.rooms.add_own_line(own, labels(), Issued::now()).await;
    }

    async fn close(&self) {
        self.rooms.close(ROOM, Issued::now()).await;
    }

    /// Returns once the server took in everything before, which the
    /// notifications send in order.
    async fn sent(&self) -> Vec<Arc<Received>> {
        self.notifications.settled().await;
        self.server.received()
    }

    async fn events(&mut self) -> Vec<Event> {
        self.notifications.settled().await;
        std::iter::from_fn(|| self.events.try_recv().ok()).collect()
    }

    /// Takes in what the user did, as `desktop::pass_on` does.
    async fn take_in_events(&mut self) {
        for event in self.events().await {
            if let Event::Dismissed { room_id } = event {
                self.rooms.dismissed(&room_id);
            }
        }
    }
}

async fn finished(
    show: JoinHandle<Result<DesktopShownData, HubError>>,
) -> Result<DesktopShownData, HubError> {
    match show.await {
        Ok(result) => result,
        Err(error) => panic!("the show did not finish: {error}"),
    }
}

async fn shown(show: JoinHandle<Result<DesktopShownData, HubError>>) -> bool {
    finished(show).await.is_ok_and(|shown| shown.shown)
}

/// Returns once the show asked how its event stands `times` times.
async fn asked(account: &FakeAccount, times: usize) {
    while account.standing_asked.load(Ordering::SeqCst) < times {
        tokio::task::yield_now().await;
    }
}

async fn picture_asked(account: &FakeAccount) {
    while lock(&account.fetched).is_empty() {
        tokio::task::yield_now().await;
    }
}

/// `notification_coordinator_test.dart`, "is asked about once more right
/// before it shows", for Linux, where Rust shows what it told of itself.
mod is_asked_about_once_more_right_before_it_shows {
    use super::*;

    #[tokio::test(crate = "meteor_net::testing::scoped")]
    async fn and_shows_as_rust_says_by_then() {
        let rig = Rig::set_up("standing-says").await;
        rig.account.stands("$new", content("$new", "secret"));

        assert!(shown(rig.told("$new")).await);

        let sent = rig.sent().await;
        let [notification] = sent.as_slice() else {
            panic!("expected one notification");
        };
        assert_eq!(notification.summary, "Room");
        assert_eq!(notification.body, "Ann: secret");
    }

    #[tokio::test(crate = "meteor_net::testing::scoped")]
    async fn and_shows_nothing_where_its_room_was_read_before_it_got_here() {
        let rig = Rig::set_up("standing-read-before").await;
        rig.account.stands("$new", read("$new"));

        assert!(!shown(rig.told("$new")).await);

        assert!(rig.sent().await.is_empty());
    }

    #[tokio::test(crate = "meteor_net::testing::scoped")]
    async fn and_shows_nothing_where_its_room_is_read_while_rust_answers() {
        let rig = Rig::set_up("standing-read-while").await;
        rig.account.stands("$new", content("$new", "hello"));
        let answer = rig.account.hold_standing();
        let show = rig.told("$new");
        asked(&rig.account, 1).await;

        rig.close().await;
        answer.cancel();

        assert!(!shown(show).await);
        assert!(rig.sent().await.is_empty());
    }

    #[tokio::test(crate = "meteor_net::testing::scoped")]
    async fn and_shows_nothing_where_the_user_left_its_room_while_rust_answers() {
        let rig = Rig::set_up("standing-left").await;
        rig.account.stands("$new", content("$new", "hello"));
        let answer = rig.account.hold_standing();
        let show = rig.told("$new");
        asked(&rig.account, 1).await;

        // The app takes the notifications of a room it no longer lists away.
        rig.close().await;
        rig.account.stands("$new", read("$new"));
        answer.cancel();

        assert!(!shown(show).await);
        assert!(rig.sent().await.is_empty());
    }

    #[tokio::test(crate = "meteor_net::testing::scoped")]
    async fn and_shows_nothing_where_notifications_are_switched_off_while_rust_answers() {
        let rig = Rig::set_up("standing-switched-off").await;
        rig.account.stands("$new", content("$new", "hello"));
        let answer = rig.account.hold_standing();
        let show = rig.told("$new");
        asked(&rig.account, 1).await;

        rig.account.switched_off.store(true, Ordering::SeqCst);
        answer.cancel();

        assert!(!shown(show).await);
        assert!(rig.sent().await.is_empty());
    }

    #[tokio::test(crate = "meteor_net::testing::scoped")]
    async fn and_shows_nothing_where_its_room_is_opened_in_front_while_rust_answers() {
        let rig = Rig::set_up("standing-opened").await;
        rig.account.stands("$new", content("$new", "hello"));
        let answer = rig.account.hold_standing();
        let show = rig.told("$new");
        asked(&rig.account, 1).await;

        *lock(&rig.account.open_in_front) = Some(ROOM.to_owned());
        answer.cancel();

        assert!(!shown(show).await);
        assert!(rig.sent().await.is_empty());
    }

    #[tokio::test(crate = "meteor_net::testing::scoped")]
    async fn and_gives_way_to_a_newer_event_told_of_while_rust_answers() {
        let rig = Rig::set_up("standing-newer").await;
        rig.account.stands("$older", content("$older", "older"));
        rig.account.stands("$newer", content("$newer", "newer"));
        let answer = rig.account.hold_standing();
        let older = rig.told("$older");
        asked(&rig.account, 1).await;
        let newer = rig.told("$newer");
        asked(&rig.account, 2).await;

        answer.cancel();

        assert!(!shown(older).await);
        assert!(shown(newer).await);
        let bodies: Vec<String> = rig
            .sent()
            .await
            .iter()
            .map(|sent| sent.body.clone())
            .collect();
        assert_eq!(bodies, ["Ann: newer"]);
    }

    #[tokio::test(crate = "meteor_net::testing::scoped")]
    async fn and_shows_nothing_where_rust_cant_say() {
        let rig = Rig::set_up("standing-cant-say").await;
        rig.account.cannot_say("$new");

        let result = finished(rig.told("$new")).await;

        assert!(result.is_err());
        assert!(rig.sent().await.is_empty());
    }

    #[tokio::test(crate = "meteor_net::testing::scoped")]
    async fn and_leaves_a_call_to_its_own_alerts() {
        let rig = Rig::set_up("standing-call").await;
        let mut ringing = content("$call", "is calling");
        ringing.ringing = Some(IncomingCallData {
            room_id: ROOM.to_owned(),
            event_id: "$call".to_owned(),
            caller: "@ann:localhost".to_owned(),
            kind: IncomingCallKindData::Ring,
            intent: None,
            expires_at_millis: 0,
        });
        rig.account.stands("$call", ringing);

        assert!(!shown(rig.told("$call")).await);
        assert!(rig.sent().await.is_empty());
    }

    #[tokio::test(crate = "meteor_net::testing::scoped")]
    async fn and_shows_nothing_of_what_was_told_of_before() {
        let rig = Rig::set_up("standing-told").await;
        rig.account.stands("$new", content("$new", "hello"));
        rig.account.mark_told("$new");

        assert!(!shown(rig.told("$new")).await);
        assert!(rig.sent().await.is_empty());
    }
}

/// `notification_service_test.dart`, "what Rust told of, with its picture
/// still on the way", for Linux.
mod with_its_picture_still_on_the_way {
    use super::*;

    async fn set_up(name: &str) -> (Rig, Gate, JoinHandle<Result<DesktopShownData, HubError>>) {
        let rig = Rig::set_up(name).await;
        let picture = png(&rig.dir, "room.png", 96);
        lock(&rig.account.pictures).insert(ROOM_URL.to_owned(), picture);
        rig.account.stands("$new", content("$new", "hello"));
        let pictures = rig.account.hold_pictures();
        let show = rig.told("$new");
        picture_asked(&rig.account).await;
        (rig, pictures, show)
    }

    #[tokio::test(crate = "meteor_net::testing::scoped")]
    async fn shows_once_the_picture_is_there() {
        let (rig, pictures, show) = set_up("picture-there").await;
        assert!(rig.sent().await.is_empty());

        pictures.cancel();

        assert!(shown(show).await);
        let sent = rig.sent().await;
        let [notification] = sent.as_slice() else {
            panic!("expected one notification");
        };
        assert_eq!(notification.body, "Ann: hello");
        assert_eq!(notification.image().map(|image| image.0), Some(96));
    }

    #[tokio::test(crate = "meteor_net::testing::scoped")]
    async fn leaves_it_to_a_newer_message_that_overtook_it() {
        let (rig, pictures, show) = set_up("picture-overtaken").await;

        // The room's picture is the same, still on the way; the newer one
        // shows what is known by then, the older line with it.
        let mut newer = message(Some("$newer"), "Ann: newer", 9);
        newer.sender_avatar_path = Some(png(&rig.dir, "ann.png", 96).display().to_string());
        rig.show(newer).await;
        pictures.cancel();

        assert!(!shown(show).await);
        let bodies: Vec<String> = rig
            .sent()
            .await
            .iter()
            .map(|sent| sent.body.clone())
            .collect();
        assert_eq!(bodies, ["Ann: hello\nAnn: newer"]);
    }

    #[tokio::test(crate = "meteor_net::testing::scoped")]
    async fn never_shows_once_its_room_was_read_meanwhile() {
        let (rig, pictures, show) = set_up("picture-read").await;

        rig.close().await;
        pictures.cancel();

        assert!(!shown(show).await);
        assert!(rig.sent().await.is_empty());
    }

    #[tokio::test(crate = "meteor_net::testing::scoped")]
    async fn never_shows_once_its_room_was_read_elsewhere_meanwhile() {
        let (rig, pictures, show) = set_up("picture-read-elsewhere").await;

        // Only the store says so, which the app has not followed yet.
        rig.account.stands("$new", read("$new"));
        pictures.cancel();

        assert!(!shown(show).await);
        assert!(rig.sent().await.is_empty());
    }

    #[tokio::test(crate = "meteor_net::testing::scoped")]
    async fn is_not_shown_by_a_newer_message_once_its_room_was_read_elsewhere_meanwhile() {
        let (rig, pictures, show) = set_up("picture-read-newer-first").await;

        // Read on another device, and a message after the read came, which
        // has a picture of its sender at hand and so shows first.
        rig.account.stands("$new", read("$new"));
        let mut newer = content("$newer", "newer");
        newer.timestamp_millis = Some(9);
        newer.sender_avatar_path = Some(png(&rig.dir, "ann.png", 96).display().to_string());
        rig.account.stands("$newer", newer);
        assert!(shown(rig.told("$newer")).await);
        pictures.cancel();

        assert!(!shown(show).await);
        let bodies: Vec<String> = rig
            .sent()
            .await
            .iter()
            .map(|sent| sent.body.clone())
            .collect();
        assert_eq!(bodies, ["Ann: newer"]);
    }

    #[tokio::test(crate = "meteor_net::testing::scoped")]
    async fn never_shows_once_its_room_was_read_while_its_picture_was_read_from_its_file() {
        let rig = Rig::set_up("picture-file-read").await;
        let mut kept = content("$new", "hello");
        kept.room_avatar_url = None;
        kept.room_avatar_path = Some(png(&rig.dir, "room.png", 96).display().to_string());
        rig.account.stands("$new", kept);
        let (reading, done_reading) = rig.rooms.hold_next_load();
        let show = rig.told("$new");
        reading.cancelled().await;

        rig.account.stands("$new", read("$new"));
        done_reading.cancel();

        assert!(!shown(show).await);
        assert!(rig.sent().await.is_empty());
    }

    #[tokio::test(crate = "meteor_net::testing::scoped")]
    async fn never_shows_once_the_user_left_its_room_meanwhile() {
        let (rig, pictures, show) = set_up("picture-left").await;

        rig.close().await;
        rig.account.stands("$new", read("$new"));
        pictures.cancel();

        assert!(!shown(show).await);
        assert!(rig.sent().await.is_empty());
    }

    #[tokio::test(crate = "meteor_net::testing::scoped")]
    async fn never_shows_once_its_room_was_opened_meanwhile() {
        let (rig, pictures, show) = set_up("picture-opened").await;

        *lock(&rig.account.open_in_front) = Some(ROOM.to_owned());
        rig.close().await;
        pictures.cancel();

        assert!(!shown(show).await);
        assert!(rig.sent().await.is_empty());
    }
}

/// `notification_service_test.dart`, "on Linux": the picture a message shows
/// with, and what happens around a launch or a switch of accounts.
mod pictures_and_launches {
    use super::*;

    #[tokio::test(crate = "meteor_net::testing::scoped")]
    async fn shows_the_sender_as_the_app_has_already_loaded_them() {
        let rig = Rig::set_up("sender-picture").await;
        let sender = png(&rig.dir, "sender.png", 96);
        let mut from = message(Some("$one"), "hello", 1);
        from.sender_avatar_path = Some(sender.display().to_string());
        from.avatar_url = Some(ROOM_URL.to_owned());

        rig.show(from).await;

        let sent = rig.sent().await;
        assert!(sent.last().and_then(|sent| sent.image()).is_some());
        assert!(lock(&rig.account.fetched).is_empty());
    }

    #[tokio::test(crate = "meteor_net::testing::scoped")]
    async fn fetches_no_sender_but_falls_back_on_the_room_avatar() {
        let rig = Rig::set_up("room-picture").await;
        let room = png(&rig.dir, "room.png", 48);
        lock(&rig.account.pictures).insert(ROOM_URL.to_owned(), room);
        let mut from = message(Some("$one"), "hello", 1);
        from.avatar_url = Some(ROOM_URL.to_owned());

        rig.show(from).await;

        let sent = rig.sent().await;
        let image = sent.last().and_then(|sent| sent.image());
        // Shown at the size of the pictures of notifications.
        assert_eq!(image.map(|image| (image.0, image.1)), Some((96, 96)));
        assert_eq!(*lock(&rig.account.fetched), [ROOM_URL]);
    }

    #[tokio::test(crate = "meteor_net::testing::scoped")]
    async fn a_message_right_after_the_launch_is_not_lost() {
        let bus = TestBus::start("right-after-launch");
        let server = FakeServer::start(&bus).await;
        let (notifications, _events) = Notifications::new(bus.bus(), None);
        let notifications = Arc::new(notifications);
        // The launch does not wait for the connection.
        let starting = tokio::spawn({
            let notifications = Arc::clone(&notifications);
            async move { notifications.start().await }
        });
        let rooms = Rooms::new(Arc::clone(&notifications));
        let ask = Ask {
            room_id: ROOM.to_owned(),
            event_id: None,
            message: Some(message(None, "hello", 1)),
            standing: None,
            in_place_of_withdrawn: false,
            labels: labels(),
        };

        let shown = rooms
            .show(&FakeAccount::default(), ask, Issued::now())
            .await;

        assert!(shown.is_ok_and(|shown| shown.shown));
        assert_eq!(server.arrival(0).await.body, "hello");
        let _ = starting.await;
    }

    #[tokio::test(crate = "meteor_net::testing::scoped")]
    async fn clicks_on_the_last_accounts_notification_are_ignored() {
        let mut rig = Rig::set_up("last-account").await;
        let gate = rig.server.hold_replies();
        let showing = {
            let (rooms, account) = (Arc::clone(&rig.rooms), Arc::clone(&rig.account));
            tokio::spawn(async move {
                let ask = Ask {
                    room_id: ROOM.to_owned(),
                    event_id: Some("$one".to_owned()),
                    message: Some(message(Some("$one"), "hello", 1)),
                    standing: None,
                    in_place_of_withdrawn: false,
                    labels: labels(),
                };
                rooms.show(account.as_ref(), ask, Issued::now()).await
            })
        };
        let sent = rig.server.arrival(0).await;

        rig.rooms.close_all(Issued::now()).await;
        rig.server.click(sent.id).await;
        gate.cancel();
        let _ = finished(showing).await;
        assert_eq!(rig.server.close(0).await, sent.id);
        rig.server.click(sent.id).await;
        rig.server.answer_at_once();

        let mut next = message(Some("$two"), "hello", 2);
        next.room_id = "!next:localhost".to_owned();
        rig.show(next).await;
        let last = match rig.sent().await.last() {
            Some(sent) => sent.id,
            None => panic!("nothing shown"),
        };
        rig.server.click(last).await;

        let opened: Vec<String> = rig
            .events()
            .await
            .into_iter()
            .filter_map(|event| match event {
                Event::Opened { room_id } => Some(room_id),
                _ => None,
            })
            .collect();
        assert_eq!(opened, ["!next:localhost"]);
    }

    #[tokio::test(crate = "meteor_net::testing::scoped")]
    async fn cancelling_closes_the_room_notification_once() {
        let rig = Rig::set_up("cancel-once").await;
        rig.show(message(Some("$one"), "hello", 1)).await;
        let id = rig.sent().await[0].id;

        rig.close().await;
        assert_eq!(rig.server.closed_ids(), [id]);
        rig.rooms.close_all(Issued::now()).await;
        assert_eq!(rig.server.closed_ids(), [id]);

        rig.show(message(Some("$two"), "hello", 2)).await;
        let next = rig.sent().await;
        assert_eq!(next.last().map(|sent| sent.replaces_id), Some(0));
    }
}

/// `notification_service_test.dart`, "as a conversation on Linux".
mod as_a_conversation {
    use super::*;

    fn bodies(sent: &[Arc<Received>]) -> Vec<String> {
        sent.iter().map(|sent| sent.body.clone()).collect()
    }

    #[tokio::test(crate = "meteor_net::testing::scoped")]
    async fn a_decrypted_line_takes_the_place_of_its_encrypted_one() {
        let rig = Rig::set_up("decrypted").await;
        rig.show(message(None, "Encrypted message", 1)).await;

        rig.replace(message(None, "Readable by now", 1)).await;

        let sent = rig.sent().await;
        let [first, replaced] = sent.as_slice() else {
            panic!("expected two notifications");
        };
        assert_eq!(replaced.body, "Readable by now");
        assert_eq!(replaced.replaces_id, first.id);
        assert_eq!(first.bool_hint("suppress-sound"), None);
        assert_eq!(replaced.bool_hint("suppress-sound"), Some(true));
    }

    #[tokio::test(crate = "meteor_net::testing::scoped")]
    async fn a_line_taken_back_leaves_the_rest_silently() {
        let rig = Rig::set_up("taken-back").await;
        let call = message(None, "Encrypted message", 1);
        rig.show(call.clone()).await;
        rig.show(message(None, "next", 2)).await;

        rig.withdraw(&call).await;

        let sent = rig.sent().await;
        let shown = &sent[2];
        assert_eq!(shown.body, "next");
        assert_eq!(shown.replaces_id, sent[0].id);
        assert_eq!(shown.bool_hint("suppress-sound"), Some(true));
    }

    #[tokio::test(crate = "meteor_net::testing::scoped")]
    async fn a_notification_left_with_no_line_goes() {
        let rig = Rig::set_up("no-line-left").await;
        let call = message(None, "Encrypted message", 1);
        rig.show(call.clone()).await;

        rig.withdraw(&call).await;

        assert_eq!(rig.server.close(0).await, rig.sent().await[0].id);
        assert!(!rig.notifications.shows(ROOM));
    }

    #[tokio::test(crate = "meteor_net::testing::scoped")]
    async fn a_redacted_line_that_was_not_told_of_last_goes_and_the_rest_stays() {
        let rig = Rig::set_up("redacted").await;
        let redacted = message(Some("$first"), "first", 1);
        rig.show(redacted.clone()).await;
        rig.show(message(Some("$second"), "second", 2)).await;

        rig.withdraw(&redacted).await;

        assert_eq!(
            bodies(&rig.sent().await).last().map(String::as_str),
            Some("second")
        );
        assert!(rig.server.closed_ids().is_empty());
    }

    mod with_a_newer_message {
        use super::*;

        fn first(body: &str) -> Message {
            message(Some("$first"), body, 1)
        }

        fn newer() -> Message {
            message(Some("$newer"), "Newer", 2)
        }

        #[tokio::test(crate = "meteor_net::testing::scoped")]
        async fn a_decrypted_line_leaves_the_latest_to_lead_to() {
            let rig = Rig::set_up("leads-to-latest").await;
            rig.show(first("Encrypted message")).await;
            rig.show(newer()).await;

            rig.replace(first("Readable by now")).await;

            let sent = rig.sent().await;
            assert_eq!(sent.len(), 3);
            assert_eq!(sent[2].body, "Readable by now\nNewer");
            assert_eq!(
                rig.rooms.target_of(ROOM).0.event_id.as_deref(),
                Some("$newer")
            );
        }

        #[tokio::test(crate = "meteor_net::testing::scoped")]
        async fn a_line_taken_away_by_a_cancel_does_not_come_back() {
            let rig = Rig::set_up("cancel-no-return").await;
            rig.show(first("Encrypted message")).await;
            rig.close().await;
            rig.show(newer()).await;

            rig.replace(first("Readable by now")).await;
            rig.show(message(Some("$next"), "next", 3)).await;

            assert_eq!(
                bodies(&rig.sent().await).last().map(String::as_str),
                Some("Newer\nnext")
            );
        }
    }

    #[tokio::test(crate = "meteor_net::testing::scoped")]
    async fn a_notification_closed_by_the_user_stays_closed_when_its_line_is_decrypted() {
        let mut rig = Rig::set_up("dismissed-decrypted").await;
        rig.show(message(None, "Encrypted message", 1)).await;
        rig.server.dismiss(rig.sent().await[0].id).await;
        rig.take_in_events().await;

        rig.replace(message(None, "Readable by now", 1)).await;
        rig.show(message(None, "next", 2)).await;

        let sent = rig.sent().await;
        assert_eq!(sent.len(), 2);
        assert!(!sent[1].body.contains("Readable by now"));
    }

    #[tokio::test(crate = "meteor_net::testing::scoped")]
    async fn a_notification_that_expired_stays_away_when_its_line_is_decrypted() {
        let mut rig = Rig::set_up("expired-decrypted").await;
        rig.show(message(None, "Encrypted message", 1)).await;
        rig.server.expire(rig.sent().await[0].id).await;
        rig.take_in_events().await;

        rig.replace(message(None, "Readable by now", 1)).await;
        rig.show(message(None, "next", 2)).await;

        let sent = rig.sent().await;
        assert_eq!(sent.len(), 2);
        assert_eq!(sent[1].replaces_id, 0);
        assert!(sent[1].body.contains("next"));
    }

    #[tokio::test(crate = "meteor_net::testing::scoped")]
    async fn replaces_the_rooms_notification_with_the_latest_lines() {
        let rig = Rig::set_up("latest-lines").await;
        rig.show(message(None, "one", 1)).await;
        rig.show(message(None, "two", 2)).await;
        let sent = rig.sent().await;
        assert_eq!(sent[1].replaces_id, sent[0].id);
        assert_eq!(sent[1].body, "one\ntwo");

        for line in 3..=super::super::super::conversation::MAX_LINES + 1 {
            rig.show(message(None, &format!("line {line}"), line as i64))
                .await;
        }

        let last = rig
            .sent()
            .await
            .last()
            .map(|sent| sent.body.clone())
            .unwrap_or_default();
        assert_eq!(
            last.split('\n').count(),
            super::super::super::conversation::MAX_LINES
        );
        assert!(!last.contains("one"));
    }

    #[tokio::test(crate = "meteor_net::testing::scoped")]
    async fn a_click_carries_the_newest_message() {
        let rig = Rig::set_up("click-newest").await;
        rig.show(message(Some("$one"), "one", 1)).await;
        rig.show(message(Some("$two"), "two", 2)).await;

        let (target, _) = rig.rooms.target_of(ROOM);

        assert_eq!(target.account_id.as_deref(), Some("account"));
        assert_eq!(target.room_id, ROOM);
        assert_eq!(target.event_id.as_deref(), Some("$two"));
    }

    #[tokio::test(crate = "meteor_net::testing::scoped")]
    async fn a_sent_reply_shows_under_the_conversation() {
        let rig = Rig::set_up("reply-shows").await;
        rig.show(message(Some("$one"), "one", 1)).await;

        rig.add_own_line("On my way", None).await;

        let sent = rig.sent().await;
        assert_eq!(sent[1].replaces_id, sent[0].id);
        assert!(sent[1].body.starts_with("one\n"));
        assert!(sent[1].body.contains("On my way"));
        assert_eq!(
            rig.rooms.target_of(ROOM).0.event_id.as_deref(),
            Some("$one")
        );
    }

    #[tokio::test(crate = "meteor_net::testing::scoped")]
    async fn a_reply_to_a_notification_gone_meanwhile_brings_nothing_back() {
        let rig = Rig::set_up("reply-gone").await;
        rig.show(message(Some("$one"), "one", 1)).await;
        rig.close().await;

        rig.add_own_line("On my way", None).await;

        assert_eq!(rig.sent().await.len(), 1);
    }

    #[tokio::test(crate = "meteor_net::testing::scoped")]
    async fn a_reply_from_another_account_or_conversation_is_not_added() {
        let rig = Rig::set_up("reply-elsewhere").await;
        rig.show(message(Some("$one"), "one", 1)).await;
        let (_, conversation) = rig.rooms.target_of(ROOM);

        let other_account = OwnLine {
            account_id: Some("other account".to_owned()),
            room_id: ROOM.to_owned(),
            conversation,
            text: "Not sent: from the other account".to_owned(),
        };
        rig.rooms
            .add_own_line(other_account, labels(), Issued::now())
            .await;
        rig.add_own_line(
            "Not sent: to the earlier one",
            conversation.map(|id| id + 1),
        )
        .await;
        rig.add_own_line("On my way", conversation).await;

        let bodies = bodies(&rig.sent().await);
        assert_eq!(bodies, ["one", "one\nOn my way"]);
    }

    #[tokio::test(crate = "meteor_net::testing::scoped")]
    async fn starts_over_once_the_user_closed_the_notification() {
        let mut rig = Rig::set_up("starts-over").await;
        rig.show(message(None, "one", 1)).await;
        rig.server.dismiss(rig.sent().await[0].id).await;
        rig.take_in_events().await;

        rig.show(message(None, "two", 2)).await;

        let sent = rig.sent().await;
        assert_eq!(sent[1].replaces_id, 0);
        assert_eq!(sent[1].body, "two");
    }

    #[tokio::test(crate = "meteor_net::testing::scoped")]
    async fn starts_over_with_a_message_right_after_the_user_closed_it_before_the_app_heard() {
        let rig = Rig::set_up("starts-over-at-once").await;
        rig.show(message(None, "one", 1)).await;
        rig.server.dismiss(rig.sent().await[0].id).await;
        // The server's signal is in; the event it makes is not taken in.
        rig.notifications.settled().await;

        rig.show(message(None, "two", 2)).await;

        let sent = rig.sent().await;
        assert_eq!(sent[1].replaces_id, 0);
        assert_eq!(sent[1].body, "two");
    }

    #[tokio::test(crate = "meteor_net::testing::scoped")]
    async fn keeps_counting_after_the_popup_merely_expired() {
        let mut rig = Rig::set_up("keeps-counting").await;
        rig.show(message(None, "one", 1)).await;
        rig.server.expire(rig.sent().await[0].id).await;
        rig.take_in_events().await;

        rig.show(message(None, "two", 2)).await;

        assert_eq!(rig.sent().await[1].body, "one\ntwo");
    }
}
