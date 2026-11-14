//! Going back through an encrypted room on a real homeserver, as the app
//! does when the user scrolls up:
//!
//! ```text
//! METEOR_TEST_HOMESERVER=http://127.0.0.1:PORT \
//!     cargo nextest run -p meteor-matrix --run-ignored only -E 'test(/timelines::live_/)'
//! ```
//!
//! The homeserver needs the accounts `tpl1` and `tpl2`, each with its name and
//! `-pass` as password, as those of `mt-hs` have. The end-to-end scenarios run
//! on Continuwuity only, in a sandbox without network or containers, and
//! Synapse runs in a container, so this is where the app's stack meets
//! Synapse's history and keys.

use super::TimelineTarget;
use crate::{
    accounts::{AccountManager, PasswordLogin, SyncPolicy},
    runtime::{
        MatrixRuntime, Session,
        testing::{Heards, SessionEnder},
    },
    send::{
        RoomMessages, SendTarget,
        live_tests::{created_room, drained, homeserver, must, saw_join, sent, synced},
    },
    testing::scratch_dir,
};
use ruma::{OwnedUserId, api::client::membership::join_room_by_id};
use serde_json::Value;
use std::{path::Path, sync::Arc};

/// More than the first look at a room brings, so that the rest is history.
const MESSAGES: usize = 45;

struct RunningApp {
    manager: Arc<AccountManager>,
    session: Arc<Session>,
    heard: Arc<Heards>,
}

/// `name` as the app runs it, not syncing until told.
async fn app_of(name: &str, dir: &Path) -> RunningApp {
    let ender = SessionEnder::default();
    let runtime = MatrixRuntime::new(ender.callback()).with_sync_on_request();
    let heard = Arc::new(Heards::default());
    let manager = AccountManager::new(heard.clone(), Arc::new(runtime), SyncPolicy::ForegroundOnly);
    manager.configure(dir.to_path_buf()).await;
    let login = PasswordLogin {
        homeserver_url: homeserver(),
        username: name.to_owned(),
        password: format!("{name}-pass"),
        device_id: None,
        expected_user_id: None,
    };
    must(manager.password_login(&manager.issue(None), login).await);
    let session = manager.foreground().and_then(|account| account.session());
    let Some(session) = session else {
        panic!("no account is running");
    };
    session.sync.encryption_set_up_tried().await;
    RunningApp {
        manager,
        session,
        heard,
    }
}

impl RunningApp {
    fn user_id(&self) -> OwnedUserId {
        self.session
            .net
            .meta()
            .map(|meta| meta.user_id.clone())
            .unwrap_or_else(|| {
                panic!("the session has no user");
            })
    }

    /// The bodies of the messages Dart would read now, oldest first. One that
    /// can't be read has none.
    fn bodies(&self, target: &TimelineTarget) -> Vec<String> {
        let Some(account) = self.manager.foreground() else {
            panic!("no account is running");
        };
        let Some(snapshot) = account.timelines().current(&target.key()) else {
            return Vec::new();
        };
        let items = snapshot.items.iter();
        let shown = items.map(|item| must(serde_json::from_slice::<Value>(&item.encoded)));
        shown
            .filter_map(|message| message["body"].as_str().map(str::to_owned))
            .filter(|body| !body.is_empty())
            .collect()
    }
}

/// The reader's device exists before anything is sent, so every key goes to
/// it the way it would: all a scroll back takes is the history and the
/// to-device messages, both from the server.
#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs METEOR_TEST_HOMESERVER"]
async fn live_scrolling_back_through_an_encrypted_room_shows_every_message() {
    let reader_dir = scratch_dir("timelines-live-scroll-reader");
    let sender_dir = scratch_dir("timelines-live-scroll-sender");
    let reader = app_of("tpl2", &reader_dir).await;
    let sender = app_of("tpl1", &sender_dir).await;
    let room_id = created_room(&sender.manager, reader.user_id()).await;
    let join = join_room_by_id::v3::Request::new(room_id.clone());
    must(reader.session.net.send(join).await);
    synced(&sender.session, &room_id).await;
    saw_join(&sender.session, &room_id, &reader.user_id()).await;
    let messages = RoomMessages::new(sender.session.clone());
    let target = SendTarget::room(room_id.clone());
    let mut wanted = Vec::new();
    for number in 1..=MESSAGES {
        let body = format!("History #{number}");
        sent(&messages, &target, &body).await;
        wanted.push(body);
    }
    drained(&sender.session).await;

    reader.session.sync.start_syncing();
    synced(&reader.session, &room_id).await;
    let timeline = TimelineTarget::room(&room_id);
    must(reader.session.timelines.open(&timeline).await);
    let mut pages_short_of_the_start = 0;
    while !must(reader.session.timelines.load_previous(&timeline, 20).await) {
        pages_short_of_the_start += 1;
    }
    reader
        .heard
        .until(|_| reader.bodies(&timeline) == wanted)
        .await;

    assert!(
        pages_short_of_the_start > 0,
        "nothing was left to scroll back to"
    );
}
