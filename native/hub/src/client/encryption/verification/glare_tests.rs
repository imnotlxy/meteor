//! SAS flows between Meteor's hub functions and a second device of the same
//! account, a plain SDK client acting like Element X or Element Web, on a
//! homeserver that hands a device its to-device messages only when the test
//! lets that device sync. The test therefore decides whether the other side's
//! ready and start reach Meteor in one response or in two, which decides
//! whether the two starts collide, and the device IDs decide which start the
//! SDK keeps.

use std::{collections::HashMap, sync::Arc};

use crate::client::session::tasks::SessionTasks;
use matrix_sdk::{
    Client, SessionMeta, SessionTokens,
    authentication::matrix::MatrixSession,
    config::SyncSettings,
    encryption::verification::VerificationRequestState,
    encryption::verification::{SasState, SasVerification, VerificationRequest},
    ruma::{
        UserId, events::key::verification::VerificationMethod, owned_room_id, owned_user_id,
        room_id, user_id,
    },
};
use matrix_sdk_ui::sync_service::SyncService;
use serde_json::{Value, json};
use tokio::{
    io::AsyncWriteExt,
    net::{TcpListener, TcpStream},
    sync::{MutexGuard, watch},
};

use super::{
    STATUS_EMISSIONS, accept_sas_verification, clear_verification_state, confirm_sas_verification,
    current_verification_status, dismiss_sas_verification, register_verification_handlers,
    sas::{RUNNING_FLOW_TASKS, current_sas_flows},
    start_sas_comparison, start_sas_verification,
};
use crate::client::{
    encryption::verification_sync::VerificationSync,
    session::lifecycle::{
        MAIN_SESSION_TESTS, current_session, replace_client_for_tests, run_in_session,
    },
    session::sync::{RoomSubscriptions, start_running_sync, stop_running_sync},
    testing::homeserver::read_request,
};
use crate::dto::{VerificationFlowData, VerificationFlowStateData};
use crate::error::ErrorCode;

const USER_ID: &str = "@me:localhost";
const METEOR_DEVICE: &str = "MMMMMETEOR";
/// Sorts before Meteor's device, so the SDK keeps this peer's start.
const WINNING_PEER: &str = "AAAAPEER";
/// Sorts after Meteor's device, so the SDK keeps Meteor's start.
const LOSING_PEER: &str = "ZZZZPEER";
const START: &str = "m.key.verification.start";

fn user() -> &'static UserId {
    user_id!("@me:localhost")
}

#[derive(Default)]
struct ServerState {
    device_keys: serde_json::Map<String, Value>,
    /// The to-device events each device gets on its next sync.
    inboxes: HashMap<String, Vec<Value>>,
    /// How many events a device's next sync may deliver at most.
    sync_limits: HashMap<String, usize>,
    /// The type of every to-device event each device sent, in order.
    sent: HashMap<String, Vec<String>>,
    /// Holds Meteor's to-device sends while set.
    hold_meteor_sends: bool,
    held_meteor_sends: usize,
    batches: u64,
}

impl ServerState {
    fn has_mail(&self, device_id: &str) -> bool {
        self.inboxes
            .get(device_id)
            .is_some_and(|inbox| !inbox.is_empty())
    }

    fn sent_by(&self, device_id: &str) -> Vec<String> {
        self.sent.get(device_id).cloned().unwrap_or_default()
    }
}

#[derive(Clone, Default)]
struct Server {
    state: Arc<watch::Sender<ServerState>>,
}

impl Server {
    async fn wait_until(&self, condition: impl Fn(&ServerState) -> bool) {
        if let Err(error) = self
            .state
            .subscribe()
            .wait_for(|state| condition(state))
            .await
        {
            panic!("the server stopped: {error:?}");
        }
    }

    /// Connects a client as `device_id`, on a port of its own so requests
    /// tell their device without reading headers.
    async fn client(&self, device_id: &'static str) -> Client {
        let listener = match TcpListener::bind("127.0.0.1:0").await {
            Ok(listener) => listener,
            Err(error) => panic!("binding failed: {error:?}"),
        };
        let address = match listener.local_addr() {
            Ok(address) => address,
            Err(error) => panic!("reading the address failed: {error:?}"),
        };
        let server = self.clone();
        tokio::spawn(async move {
            while let Ok((stream, _)) = listener.accept().await {
                tokio::spawn(server.clone().serve(device_id, stream));
            }
        });
        let client = match Client::builder()
            .homeserver_url(format!("http://{address}"))
            .build()
            .await
        {
            Ok(client) => client,
            Err(error) => panic!("building the client failed: {error:?}"),
        };
        let session = MatrixSession {
            meta: SessionMeta {
                user_id: owned_user_id!("@me:localhost"),
                device_id: device_id.into(),
            },
            tokens: SessionTokens {
                access_token: format!("token-{device_id}"),
                refresh_token: None,
            },
        };
        if let Err(error) = client.restore_session(session).await {
            panic!("restoring the session failed: {error:?}");
        }
        client
    }

    async fn serve(self, device_id: &'static str, mut stream: TcpStream) {
        let mut buffer = Vec::new();
        while let Some((line, body)) = read_request(&mut stream, &mut buffer).await {
            let body: Value = serde_json::from_slice(&body).unwrap_or_default();
            let (status, response) = self.respond(device_id, &line, body).await;
            let response = format!(
                "HTTP/1.1 {status}\r\ncontent-type: application/json\r\ncontent-length: {}\r\n\r\n{response}",
                response.len()
            );
            if stream.write_all(response.as_bytes()).await.is_err() {
                return;
            }
        }
    }

    async fn respond(&self, device_id: &str, line: &str, body: Value) -> (&'static str, String) {
        if line.contains("/_matrix/client/versions") {
            return ok(json!({ "versions": ["v1.11"] }));
        }
        if line.contains("/sync") {
            return ok(self.sync(device_id));
        }
        if line.contains("/keys/upload") {
            if let Some(keys) = body.get("device_keys") {
                self.state.send_modify(|state| {
                    state.device_keys.insert(device_id.to_owned(), keys.clone());
                });
            }
            return ok(json!({ "one_time_key_counts": { "signed_curve25519": 50 } }));
        }
        if line.contains("/keys/query") {
            let keys = self.state.borrow().device_keys.clone();
            return ok(json!({ "device_keys": { USER_ID: keys }, "failures": {} }));
        }
        if line.starts_with("PUT") && line.contains("/sendToDevice/") {
            self.send_to_device(device_id, line, body).await;
            return ok(json!({}));
        }
        (
            "404 Not Found",
            json!({ "errcode": "M_NOT_FOUND", "error": "not here" }).to_string(),
        )
    }

    fn sync(&self, device_id: &str) -> Value {
        let mut events = Vec::new();
        let mut batch = 0;
        self.state.send_modify(|state| {
            let limit = state.sync_limits.remove(device_id).unwrap_or(usize::MAX);
            let inbox = state.inboxes.entry(device_id.to_owned()).or_default();
            events = inbox.drain(..limit.min(inbox.len())).collect();
            state.batches += 1;
            batch = state.batches;
        });
        json!({
            "next_batch": format!("s{batch}"),
            "to_device": { "events": events },
            "device_one_time_keys_count": { "signed_curve25519": 50 },
        })
    }

    async fn send_to_device(&self, sender_device: &str, line: &str, body: Value) {
        if sender_device == METEOR_DEVICE && self.state.borrow().hold_meteor_sends {
            self.state.send_modify(|state| state.held_meteor_sends += 1);
            self.wait_until(|state| !state.hold_meteor_sends).await;
        }
        let event_type = line
            .split("/sendToDevice/")
            .nth(1)
            .and_then(|rest| rest.split('/').next())
            .unwrap_or_default()
            .to_owned();
        self.state.send_modify(|state| {
            state
                .sent
                .entry(sender_device.to_owned())
                .or_default()
                .push(event_type.clone());
            let Some(messages) = body["messages"][USER_ID].as_object() else {
                return;
            };
            let all_devices: Vec<String> = state.device_keys.keys().cloned().collect();
            for (target, content) in messages {
                let targets = if target == "*" {
                    all_devices
                        .iter()
                        .filter(|device| *device != sender_device)
                        .cloned()
                        .collect()
                } else {
                    vec![target.clone()]
                };
                for target in targets {
                    state.inboxes.entry(target).or_default().push(json!({
                        "type": event_type,
                        "sender": USER_ID,
                        "content": content,
                    }));
                }
            }
        });
    }
}

fn ok(body: Value) -> (&'static str, String) {
    ("200 OK", body.to_string())
}

/// How the peer device behaves, after the apps that inspired it.
#[derive(Clone, Copy)]
struct Peer {
    /// Starts SAS as soon as a request is ready, like Element X.
    starts_sas: bool,
}

const ELEMENT_X: Peer = Peer { starts_sas: true };
/// Waits for the other side to start, like Element Web.
const ELEMENT_WEB: Peer = Peer { starts_sas: false };

/// What the pump waits for.
#[derive(Clone, Copy, Debug)]
enum Goal {
    /// Both sides show the emoji.
    Comparing,
    Done,
    /// Meteor's flow ended without success.
    Cancelled,
}

/// Meteor installed as the main client with a peer device both know.
struct Setup {
    server: Server,
    meteor: Arc<Client>,
    peer: Client,
    peer_behaviour: Peer,
    _serial: MutexGuard<'static, ()>,
}

impl Setup {
    async fn new(peer_device: &'static str, peer_behaviour: Peer) -> Self {
        let serial = MAIN_SESSION_TESTS.lock().await;
        let server = Server::default();
        let meteor = Arc::new(server.client(METEOR_DEVICE).await);
        stop_running_sync(&crate::client::session::registry::current()).await;
        let ended = replace_client_for_tests(Some(meteor.clone())).await;
        clear_verification_state(&ended).await;
        start_running_sync(&crate::client::session::registry::current()).await;
        register_verification_handlers(&meteor);
        let peer = server.client(peer_device).await;
        let setup = Self {
            server,
            meteor,
            peer,
            peer_behaviour,
            _serial: serial,
        };
        // Both upload their keys on their first sync, then fetch each other's.
        setup.sync_meteor().await;
        sync(&setup.peer).await;
        for client in [&*setup.meteor, &setup.peer] {
            if let Err(error) = client.encryption().request_user_identity(user()).await {
                panic!("fetching the account's devices failed: {error:?}");
            }
        }
        for (client, device_id) in [(&*setup.meteor, peer_device), (&setup.peer, METEOR_DEVICE)] {
            match client
                .encryption()
                .get_device(user(), device_id.into())
                .await
            {
                Ok(Some(_)) => {}
                other => panic!("{device_id} is unknown to the other device: {other:?}"),
            }
        }
        setup
    }

    async fn sync_meteor(&self) {
        sync(&self.meteor).await;
    }

    /// Delivers at most `limit` of the events waiting for Meteor.
    async fn sync_meteor_limited(&self, limit: usize) {
        self.server.state.send_modify(|state| {
            state.sync_limits.insert(METEOR_DEVICE.to_owned(), limit);
        });
        sync(&self.meteor).await;
    }

    /// Syncs the peer and lets it react to the flow like `peer_behaviour`.
    async fn sync_peer(&self, flow_id: &str) {
        sync(&self.peer).await;
        self.peer_reacts(flow_id).await;
    }

    async fn peer_requests(&self) -> VerificationRequest {
        let device = match self
            .peer
            .encryption()
            .get_device(user(), METEOR_DEVICE.into())
            .await
        {
            Ok(Some(device)) => device,
            other => panic!("the peer does not know Meteor's device: {other:?}"),
        };
        match device
            .request_verification_with_methods(vec![VerificationMethod::SasV1])
            .await
        {
            Ok(request) => request,
            Err(error) => panic!("the peer could not request verification: {error:?}"),
        }
    }

    async fn peer_request(&self, flow_id: &str) -> Option<VerificationRequest> {
        self.peer
            .encryption()
            .get_verification_request(user(), flow_id)
            .await
    }

    /// Answers whatever the peer got, as the apps it stands for do: accepts
    /// requests and the other side's start, and starts when it should.
    async fn peer_reacts(&self, flow_id: &str) {
        if let Some(request) = self.peer_request(flow_id).await {
            if let VerificationRequestState::Requested { .. } = request.state()
                && !request.we_started()
                && let Err(error) = request
                    .accept_with_methods(vec![VerificationMethod::SasV1])
                    .await
            {
                panic!("the peer could not accept: {error:?}");
            }
            if let VerificationRequestState::Ready { .. } = request.state()
                && self.peer_behaviour.starts_sas
                && let Err(error) = request.start_sas().await
            {
                panic!("the peer could not start: {error:?}");
            }
            if let Some(sas) = current_sas(&request)
                && matches!(sas.state(), SasState::Started { .. })
                && let Err(error) = sas.accept().await
            {
                panic!("the peer could not accept the start: {error:?}");
            }
        }
    }

    /// Lets each device sync whenever mail waits for it until `goal`.
    async fn pump_until(&self, flow_id: &str, goal: Goal) {
        loop {
            let mut server_changes = self.server.state.subscribe();
            let mut emissions = STATUS_EMISSIONS.subscribe();
            if self.reached(flow_id, goal).await {
                return;
            }
            if self.server.state.borrow().has_mail(METEOR_DEVICE) {
                self.sync_meteor().await;
                continue;
            }
            if self.server.state.borrow().has_mail(self.peer_device()) {
                self.sync_peer(flow_id).await;
                continue;
            }
            tokio::select! {
                _ = server_changes.changed() => {}
                _ = emissions.changed() => {}
            }
        }
    }

    async fn reached(&self, flow_id: &str, goal: Goal) -> bool {
        let meteor_state = meteor_flow(flow_id).map(|flow| flow.state);
        let peer_request = self.peer_request(flow_id).await;
        match goal {
            Goal::Comparing => {
                meteor_state == Some(VerificationFlowStateData::ReadyToCompare)
                    && peer_request
                        .as_ref()
                        .and_then(current_sas)
                        .is_some_and(|sas| matches!(sas.state(), SasState::KeysExchanged { .. }))
            }
            Goal::Done => {
                if meteor_state == Some(VerificationFlowStateData::Cancelled) {
                    panic!(
                        "Meteor's flow was cancelled: {:?}",
                        meteor_cancellation(flow_id)
                    );
                }
                meteor_state == Some(VerificationFlowStateData::Done)
                    && peer_request.is_some_and(|request| request.is_done())
            }
            Goal::Cancelled => meteor_state == Some(VerificationFlowStateData::Cancelled),
        }
    }

    fn peer_device(&self) -> &str {
        match self.peer.device_id() {
            Some(device_id) => device_id.as_str(),
            None => panic!("the peer has no device"),
        }
    }

    fn sent_by(&self, device_id: &str) -> Vec<String> {
        self.server.state.borrow().sent_by(device_id)
    }

    /// Compares and confirms on both sides.
    async fn complete(&self, flow_id: &str) {
        self.pump_until(flow_id, Goal::Comparing).await;
        assert_eq!(meteor_flow(flow_id).map(|flow| flow.emojis.len()), Some(7));
        if let Err(error) = confirm_sas_verification(USER_ID.to_owned(), flow_id.to_owned()).await {
            panic!("confirming failed: {}", error.message);
        }
        let peer_sas = self
            .peer_request(flow_id)
            .await
            .as_ref()
            .and_then(current_sas);
        match peer_sas {
            Some(sas) => {
                if let Err(error) = sas.confirm().await {
                    panic!("the peer could not confirm: {error:?}");
                }
            }
            None => panic!("the peer has no SAS to confirm"),
        }
        self.pump_until(flow_id, Goal::Done).await;
    }

    /// The SAS Meteor's SDK holds for the flow right now.
    async fn meteor_sas(&self, flow_id: &str) -> SasVerification {
        sas_held_by(&self.meteor, flow_id).await
    }

    async fn peer_sas(&self, flow_id: &str) -> SasVerification {
        sas_held_by(&self.peer, flow_id).await
    }

    /// Follows the flow the way in-room flows keep their room subscribed,
    /// returning the subscriptions and the task that releases the room.
    async fn follow_as_room_flow(
        &self,
        flow_id: &str,
    ) -> (Arc<RoomSubscriptions>, tokio::task::JoinHandle<()>) {
        let request = match self
            .meteor
            .encryption()
            .get_verification_request(user(), flow_id)
            .await
        {
            Some(request) => request,
            None => panic!("Meteor's SDK has no request {flow_id}"),
        };
        let subscriptions = match SyncService::builder((*self.meteor).clone()).build().await {
            Ok(service) => Arc::new(RoomSubscriptions::new(Arc::new(service))),
            Err(error) => panic!("building the sync service failed: {error:?}"),
        };
        let sync = VerificationSync::start(
            (*self.meteor).clone(),
            subscriptions.clone(),
            current_session(),
            &SessionTasks::new(),
        );
        let release = sync
            .follow_for_tests(room_id!("!flow:localhost"), request)
            .await;
        assert_eq!(
            subscriptions.pinned_for_tests().await,
            [owned_room_id!("!flow:localhost")].into()
        );
        (subscriptions, release)
    }
}

async fn sync(client: &Client) {
    if let Err(error) = client.sync_once(SyncSettings::default()).await {
        panic!("syncing failed: {error:?}");
    }
}

async fn sas_held_by(client: &Client, flow_id: &str) -> SasVerification {
    let verification = client.encryption().get_verification(user(), flow_id).await;
    match verification.and_then(|verification| verification.sas()) {
        Some(sas) => sas,
        None => panic!("{:?} holds no SAS for {flow_id}", client.device_id()),
    }
}

/// A SAS the SDK replaced is dropped where it was: never answered, never
/// cancelled.
fn was_replaced(sas: &SasVerification) -> bool {
    matches!(sas.state(), SasState::Created { .. })
}

fn current_sas(request: &VerificationRequest) -> Option<SasVerification> {
    match request.state() {
        VerificationRequestState::Transitioned { verification, .. } => verification.sas(),
        _ => None,
    }
}

fn meteor_flow(flow_id: &str) -> Option<VerificationFlowData> {
    current_sas_flows()
        .into_iter()
        .find(|flow| flow.flow_id == flow_id)
}

fn meteor_cancellation(flow_id: &str) -> Option<(bool, String)> {
    meteor_flow(flow_id)?
        .cancellation
        .map(|cancellation| (cancellation.cancelled_by_us, cancellation.reason))
}

async fn meteor_requests(peer_device: &str) -> String {
    match start_sas_verification(peer_device.to_owned()).await {
        Ok(flow_id) => flow_id,
        Err(error) => panic!("requesting failed: {}", error.message),
    }
}

/// The outcome stays in a fresh status read, as Dart reloads it after a hot
/// restart, until it is dismissed.
async fn outcome_survives_until_dismissed(flow_id: &str, state: VerificationFlowStateData) {
    let status = current_verification_status().await;
    let flow = status.flows.iter().find(|flow| flow.flow_id == flow_id);
    assert_eq!(flow.map(|flow| flow.state), Some(state));
    assert_eq!(
        current_verification_status()
            .await
            .flows
            .iter()
            .filter(|flow| flow.flow_id == flow_id)
            .count(),
        1,
        "reading the status changes nothing"
    );
    dismiss_sas_verification(USER_ID.to_owned(), flow_id.to_owned()).await;
    assert!(
        current_verification_status()
            .await
            .flows
            .iter()
            .all(|flow| flow.flow_id != flow_id)
    );
}

#[derive(Clone, Copy)]
enum Ending {
    BothConfirm,
    PeerCancels,
}

struct Collision {
    flow_id: String,
    /// The SAS each side started.
    meteors_start: SasVerification,
    peers_start: SasVerification,
    _setup: Setup,
}

/// The peer answers Meteor's request with its ready and its start in two
/// responses, so Meteor starts from the ready event's handler and the two
/// starts collide.
async fn starts_collide(peer_device: &'static str, ending: Ending) -> Collision {
    let setup = Setup::new(peer_device, ELEMENT_X).await;
    let flow_id = meteor_requests(peer_device).await;
    setup.sync_peer(&flow_id).await;
    assert_eq!(
        setup.sent_by(peer_device),
        ["m.key.verification.ready", START],
        "the peer answers with its ready and its start"
    );
    let peers_start = setup.peer_sas(&flow_id).await;

    setup.sync_meteor_limited(1).await;
    assert_eq!(
        setup.sent_by(METEOR_DEVICE),
        ["m.key.verification.request", START],
        "Meteor starts as soon as it reads the ready event"
    );
    let meteors_start = setup.meteor_sas(&flow_id).await;
    let (subscriptions, release) = setup.follow_as_room_flow(&flow_id).await;

    setup.sync_meteor().await;
    setup.sync_peer(&flow_id).await;
    setup.pump_until(&flow_id, Goal::Comparing).await;
    assert!(
        !release.is_finished(),
        "the room stays subscribed while the kept SAS is under way"
    );
    match ending {
        Ending::BothConfirm => setup.complete(&flow_id).await,
        Ending::PeerCancels => {
            match setup.peer_request(&flow_id).await {
                Some(request) => {
                    if let Err(error) = request.cancel().await {
                        panic!("the peer could not cancel: {error:?}");
                    }
                }
                None => panic!("the peer has no request"),
            }
            setup.pump_until(&flow_id, Goal::Cancelled).await;
            assert_eq!(
                meteor_cancellation(&flow_id).map(|(by_us, _)| by_us),
                Some(false)
            );
        }
    }
    if let Err(error) = release.await {
        panic!("releasing the room failed: {error:?}");
    }
    assert!(subscriptions.pinned_for_tests().await.is_empty());
    Collision {
        flow_id,
        meteors_start,
        peers_start,
        _setup: setup,
    }
}

#[tokio::test]
async fn the_peers_start_replaces_meteors_and_the_flow_completes() {
    let collision = starts_collide(WINNING_PEER, Ending::BothConfirm).await;
    assert!(
        was_replaced(&collision.meteors_start),
        "Meteor's SDK replaced Meteor's SAS with the peer's"
    );
    assert!(collision.peers_start.is_done());
    outcome_survives_until_dismissed(&collision.flow_id, VerificationFlowStateData::Done).await;
}

#[tokio::test]
async fn meteors_start_replaces_the_peers_and_the_flow_completes() {
    let collision = starts_collide(LOSING_PEER, Ending::BothConfirm).await;
    assert!(collision.meteors_start.is_done());
    assert!(
        was_replaced(&collision.peers_start),
        "the peer's SDK replaced the peer's SAS with Meteor's"
    );
    outcome_survives_until_dismissed(&collision.flow_id, VerificationFlowStateData::Done).await;
}

#[tokio::test]
async fn a_cancellation_after_the_replacement_ends_the_flow_and_releases_the_room() {
    let collision = starts_collide(WINNING_PEER, Ending::PeerCancels).await;
    assert!(was_replaced(&collision.meteors_start));
    outcome_survives_until_dismissed(&collision.flow_id, VerificationFlowStateData::Cancelled)
        .await;
}

/// Meteor processes the peer's start before the ready event's handler runs,
/// so it follows the peer's start without starting.
#[tokio::test]
async fn a_ready_and_start_in_one_response_need_no_start_of_meteor() {
    let setup = Setup::new(WINNING_PEER, ELEMENT_X).await;
    let flow_id = meteor_requests(WINNING_PEER).await;
    setup.sync_peer(&flow_id).await;
    setup.sync_meteor().await;
    setup.complete(&flow_id).await;
    assert!(
        !setup
            .sent_by(METEOR_DEVICE)
            .iter()
            .any(|sent| sent == START)
    );
}

#[tokio::test]
async fn the_accepter_follows_a_peer_that_starts() {
    let setup = Setup::new(WINNING_PEER, ELEMENT_X).await;
    let flow_id = setup.peer_requests().await.flow_id().to_owned();
    setup.sync_meteor().await;
    assert_eq!(
        meteor_flow(&flow_id).map(|flow| (flow.state, flow.we_started)),
        Some((VerificationFlowStateData::Requested, false))
    );
    if let Err(error) = accept_sas_verification(USER_ID.to_owned(), flow_id.clone()).await {
        panic!("accepting failed: {}", error.message);
    }
    setup.complete(&flow_id).await;
    assert!(
        !setup
            .sent_by(METEOR_DEVICE)
            .iter()
            .any(|sent| sent == START)
    );
}

/// Against a peer that never starts, the accepter waits until the user
/// starts the comparison.
#[tokio::test]
async fn the_accepter_waits_for_a_peer_that_does_not_start_until_the_user_starts() {
    let setup = Setup::new(WINNING_PEER, ELEMENT_WEB).await;
    let flow_id = setup.peer_requests().await.flow_id().to_owned();
    setup.sync_meteor().await;
    if let Err(error) = accept_sas_verification(USER_ID.to_owned(), flow_id.clone()).await {
        panic!("accepting failed: {}", error.message);
    }
    setup.sync_peer(&flow_id).await;
    assert!(!setup.server.state.borrow().has_mail(METEOR_DEVICE));
    assert_eq!(setup.sent_by(METEOR_DEVICE), ["m.key.verification.ready"]);
    assert_eq!(
        meteor_flow(&flow_id).map(|flow| (flow.state, flow.can_start)),
        Some((VerificationFlowStateData::Ready, true))
    );

    if let Err(error) = start_sas_comparison(USER_ID.to_owned(), flow_id.clone()).await {
        panic!("starting failed: {}", error.message);
    }
    assert_eq!(
        setup.sent_by(METEOR_DEVICE).last().map(String::as_str),
        Some(START)
    );
    assert_eq!(
        meteor_flow(&flow_id).map(|flow| flow.can_start),
        Some(false)
    );
    let meteors_start = setup.meteor_sas(&flow_id).await;
    setup.complete(&flow_id).await;
    assert!(meteors_start.is_done());
}

/// A request that comes back after the account was switched, or reaches an
/// event handler of the ended session, never shows up in the next session.
#[tokio::test]
async fn writes_for_an_ended_session_are_dropped() {
    let setup = Setup::new(WINNING_PEER, ELEMENT_WEB).await;
    setup
        .server
        .state
        .send_modify(|state| state.hold_meteor_sends = true);
    let ended_session = current_session();
    let requesting = tokio::spawn(run_in_session(
        ended_session,
        start_sas_verification(WINNING_PEER.to_owned()),
    ));
    setup
        .server
        .wait_until(|state| state.held_meteor_sends == 1)
        .await;

    let ended = replace_client_for_tests(Some(setup.meteor.clone())).await;
    clear_verification_state(&ended).await;
    setup
        .server
        .state
        .send_modify(|state| state.hold_meteor_sends = false);
    match requesting.await {
        Ok(Err(error)) => assert_eq!(error.code, ErrorCode::SessionEnded),
        Ok(Ok(flow_id)) => panic!("the late request {flow_id} was tracked"),
        Err(error) => panic!("the request panicked: {error:?}"),
    }
    assert!(current_sas_flows().is_empty());

    setup.peer_requests().await;
    setup.sync_meteor().await;
    assert!(
        current_sas_flows().is_empty(),
        "the ended session's event handlers track nothing"
    );
}

/// The flow's task waits for a peer that never answers until the session
/// ends.
#[tokio::test]
async fn ending_the_session_stops_every_flow_task() {
    let _setup = Setup::new(WINNING_PEER, ELEMENT_WEB).await;
    meteor_requests(WINNING_PEER).await;
    assert_eq!(current_sas_flows().len(), 1);
    if let Err(error) = RUNNING_FLOW_TASKS
        .subscribe()
        .wait_for(|running| *running == 1)
        .await
    {
        panic!("the task counter closed: {error:?}");
    }

    stop_running_sync(&crate::client::session::registry::current()).await;
    assert_eq!(*RUNNING_FLOW_TASKS.borrow(), 0);
    let ended = replace_client_for_tests(None).await;
    clear_verification_state(&ended).await;
    assert!(current_sas_flows().is_empty());
}
