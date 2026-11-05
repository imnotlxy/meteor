//! End-to-end SAS verification between Meteor's real hub functions and a peer
//! that behaves like Element X (accepts requests, starts SAS as soon as the
//! request is ready, accepts every SAS the request transitions to, confirms
//! the emoji). The SDK settles a start collision by comparing user IDs and
//! then device IDs, so every scenario pins both to decide who wins.
//!
//! They need a real homeserver, so they are ignored by default:
//!
//! ```text
//! mt-hs up sas            # prints HS=http://localhost:PORT
//! METEOR_TEST_HOMESERVER=http://localhost:PORT \
//!     cargo nextest run -p hub --run-ignored only -E 'test(/live_tests/)'
//! mt-hs down sas
//! ```

use std::{
    future::Future,
    sync::Arc,
    time::{Duration, SystemTime, UNIX_EPOCH},
};

use crate::client::testing::{ScratchDir, scratch_dir};
use futures_util::StreamExt;
use matrix_sdk::{
    Client,
    config::SyncSettings,
    encryption::{
        EncryptionSettings,
        verification::{SasState, SasVerification, VerificationRequest, VerificationRequestState},
    },
    ruma::{
        OwnedUserId, UserId,
        api::client::{account::register, uiaa},
        events::{
            key::verification::{
                VerificationMethod, cancel::CancelCode,
                request::ToDeviceKeyVerificationRequestEvent,
            },
            room::{
                member::MembershipState,
                message::{MessageType, OriginalSyncRoomMessageEvent},
            },
        },
    },
};
use tokio::sync::watch;

use super::{
    accept_sas_verification, cancel_sas_verification, confirm_sas_verification,
    current_verification_status, dismiss_sas_verification, start_sas_comparison,
    start_sas_verification, start_user_verification, user_verification_status,
};
use crate::client::session::lifecycle::{configure_app_data_dir, current_client, login_as_device};
use crate::dto::{
    UserVerificationStatusData, VerificationFlowData, VerificationFlowStateData,
    VerificationStatusResponse,
};
use crate::ffi::events::posted_events_for_tests;

pub(in crate::client) const PASSWORD: &str = "meteor-sas-test-pass";
const REGISTRATION_TOKEN: &str = "meteor-dev";
/// Bounds every wait so a stuck flow fails by name before nextest kills it.
/// Continuwuity sometimes leaves a long poll asleep when an event lands while
/// the poll is being set up, so an event can take one 30s poll to arrive.
const STEP_LIMIT: Duration = Duration::from_secs(45);

pub(in crate::client) fn homeserver() -> String {
    match std::env::var("METEOR_TEST_HOMESERVER") {
        Ok(url) => url,
        Err(_) => panic!("set METEOR_TEST_HOMESERVER to a private homeserver from `mt-hs up`"),
    }
}

pub(in crate::client) fn nonce() -> String {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|elapsed| elapsed.as_nanos())
        .unwrap_or_default();
    format!("{}-{nanos}", std::process::id())
}

pub(in crate::client) async fn within<T>(what: &str, future: impl Future<Output = T>) -> T {
    match tokio::time::timeout(STEP_LIMIT, future).await {
        Ok(value) => value,
        Err(_) => panic!("timed out waiting for {what}"),
    }
}

pub(in crate::client) async fn register(homeserver: &str, username: &str) -> OwnedUserId {
    let client = match Client::builder().homeserver_url(homeserver).build().await {
        Ok(client) => client,
        Err(error) => panic!("building the registration client failed: {error:?}"),
    };
    let mut request = register::v3::Request::new();
    request.username = Some(username.to_owned());
    request.password = Some(PASSWORD.to_owned());
    request.inhibit_login = true;
    let response = match client.matrix_auth().register(request.clone()).await {
        Ok(response) => response,
        Err(error) => {
            let Some(info) = error.as_uiaa_response() else {
                panic!("registering {username} failed: {error:?}");
            };
            let mut token = uiaa::RegistrationToken::new(REGISTRATION_TOKEN.to_owned());
            token.session = info.session.clone();
            request.auth = Some(uiaa::AuthData::RegistrationToken(token));
            match client.matrix_auth().register(request).await {
                Ok(response) => response,
                Err(error) => panic!("registering {username} failed: {error:?}"),
            }
        }
    };
    response.user_id
}

#[derive(Clone)]
pub(super) struct PeerBehaviour {
    accepts_requests: bool,
    starts_sas: bool,
}

pub(super) const ELEMENT_X: PeerBehaviour = PeerBehaviour {
    accepts_requests: true,
    starts_sas: true,
};

#[derive(Clone, Debug, PartialEq)]
pub(super) enum PeerOutcome {
    Done,
    Cancelled(CancelCode),
}

#[derive(Clone, Default)]
struct PeerLog {
    requests: Vec<String>,
    /// Flows that reached a SAS, ours or Meteor's.
    transitioned: Vec<String>,
    outcomes: Vec<(String, PeerOutcome)>,
}

pub(super) struct Peer {
    pub(super) client: Client,
    log: Arc<watch::Sender<PeerLog>>,
    behaviour: PeerBehaviour,
    sync: std::sync::Mutex<Option<tokio::task::AbortHandle>>,
}

impl Peer {
    pub(super) async fn login(
        homeserver: &str,
        user_id: &UserId,
        device_id: &str,
        behaviour: PeerBehaviour,
    ) -> Peer {
        let client = match Client::builder()
            .homeserver_url(homeserver)
            .with_encryption_settings(EncryptionSettings {
                auto_enable_cross_signing: true,
                ..Default::default()
            })
            .build()
            .await
        {
            Ok(client) => client,
            Err(error) => panic!("building the peer failed: {error:?}"),
        };
        if let Err(error) = client
            .matrix_auth()
            .login_username(user_id, PASSWORD)
            .device_id(device_id)
            .send()
            .await
        {
            panic!("peer login failed: {error:?}");
        }
        client
            .encryption()
            .wait_for_e2ee_initialization_tasks()
            .await;

        let log = Arc::new(watch::Sender::new(PeerLog::default()));
        Self::handle_requests(&client, &log, behaviour.clone());
        let peer = Peer {
            client,
            log,
            behaviour,
            sync: std::sync::Mutex::new(None),
        };
        peer.start_syncing();
        peer
    }

    fn sync_slot(&self) -> std::sync::MutexGuard<'_, Option<tokio::task::AbortHandle>> {
        match self.sync.lock() {
            Ok(slot) => slot,
            Err(poisoned) => poisoned.into_inner(),
        }
    }

    pub(super) fn start_syncing(&self) {
        let client = self.client.clone();
        let task = tokio::spawn(async move {
            let _ = client.sync(SyncSettings::default()).await;
        });
        *self.sync_slot() = Some(task.abort_handle());
    }

    /// As when the device goes offline: what is sent to it waits on the server.
    pub(super) fn stop_syncing(&self) {
        if let Some(sync) = self.sync_slot().take() {
            sync.abort();
        }
    }

    fn handle_requests(
        client: &Client,
        log: &Arc<watch::Sender<PeerLog>>,
        behaviour: PeerBehaviour,
    ) {
        let to_device_log = log.clone();
        let to_device_behaviour = behaviour.clone();
        client.add_event_handler(
            move |event: ToDeviceKeyVerificationRequestEvent, client: Client| {
                let log = to_device_log.clone();
                let behaviour = to_device_behaviour.clone();
                async move {
                    let flow_id = event.content.transaction_id.to_string();
                    receive_request(client, log, behaviour, event.sender, flow_id).await;
                }
            },
        );
        let room_log = log.clone();
        client.add_event_handler(move |event: OriginalSyncRoomMessageEvent, client: Client| {
            let log = room_log.clone();
            let behaviour = behaviour.clone();
            async move {
                let MessageType::VerificationRequest(content) = &event.content.msgtype else {
                    return;
                };
                if Some(content.to.as_ref()) != client.user_id() {
                    return;
                }
                let flow_id = event.event_id.to_string();
                receive_request(client, log, behaviour, event.sender, flow_id).await;
            }
        });
    }

    fn user_id(&self) -> OwnedUserId {
        match self.client.user_id() {
            Some(user_id) => user_id.to_owned(),
            None => panic!("the peer is not logged in"),
        }
    }

    async fn verify_device(&self, device_id: &str) -> String {
        let device = self.wait_for_device(&self.user_id(), device_id).await;
        let request = match device.request_verification().await {
            Ok(request) => request,
            Err(error) => panic!("the peer could not request verification: {error:?}"),
        };
        let flow_id = request.flow_id().to_owned();
        tokio::spawn(follow_request(
            request,
            self.log.clone(),
            self.behaviour.clone(),
        ));
        flow_id
    }

    /// The SDK ignores requests from devices it has not downloaded yet.
    pub(super) async fn wait_for_device(
        &self,
        user_id: &UserId,
        device_id: &str,
    ) -> matrix_sdk::encryption::identities::Device {
        within("Meteor's device on the peer", async {
            loop {
                let _ = self
                    .client
                    .encryption()
                    .request_user_identity(user_id)
                    .await;
                if let Ok(Some(device)) = self
                    .client
                    .encryption()
                    .get_device(user_id, device_id.into())
                    .await
                {
                    return device;
                }
                tokio::time::sleep(Duration::from_millis(100)).await;
            }
        })
        .await
    }

    async fn wait_for_request(&self) -> String {
        let mut log = self.log.subscribe();
        let log = within(
            "a request on the peer",
            log.wait_for(|log| !log.requests.is_empty()),
        )
        .await;
        match log {
            Ok(log) => log.requests[0].clone(),
            Err(_) => panic!("the peer log closed"),
        }
    }

    async fn wait_for_outcome(&self, flow_id: &str) -> PeerOutcome {
        let mut log = self.log.subscribe();
        let log = within(
            "the peer to finish the flow",
            log.wait_for(|log| log.outcomes.iter().any(|(flow, _)| flow == flow_id)),
        )
        .await;
        match log {
            Ok(log) => match log.outcomes.iter().find(|(flow, _)| flow == flow_id) {
                Some((_, outcome)) => outcome.clone(),
                None => panic!("the outcome vanished"),
            },
            Err(_) => panic!("the peer log closed"),
        }
    }
}

async fn receive_request(
    client: Client,
    log: Arc<watch::Sender<PeerLog>>,
    behaviour: PeerBehaviour,
    sender: OwnedUserId,
    flow_id: String,
) {
    let Some(request) = client
        .encryption()
        .get_verification_request(&sender, &flow_id)
        .await
    else {
        return;
    };
    log.send_modify(|log| log.requests.push(flow_id));
    if behaviour.accepts_requests
        && let Err(error) = request
            .accept_with_methods(vec![VerificationMethod::SasV1])
            .await
    {
        panic!("the peer could not accept: {error:?}");
    }
    tokio::spawn(follow_request(request, log, behaviour));
}

/// Mirrors `SessionVerificationController::listen_to_verification_request_changes`
/// of the SDK's FFI bindings, which Element X drives.
async fn follow_request(
    request: VerificationRequest,
    log: Arc<watch::Sender<PeerLog>>,
    behaviour: PeerBehaviour,
) {
    let flow_id = request.flow_id().to_owned();
    let mut changes = request.changes();
    let mut state = Some(request.state());
    while let Some(current) = state {
        match current {
            VerificationRequestState::Ready { .. } if behaviour.starts_sas => {
                if let Ok(Some(sas)) = request.start_sas().await {
                    tokio::spawn(follow_sas(sas));
                }
            }
            VerificationRequestState::Transitioned { verification, .. } => {
                log.send_modify(|log| log.transitioned.push(flow_id.clone()));
                if let Some(sas) = verification.sas()
                    && sas.accept().await.is_ok()
                {
                    tokio::spawn(follow_sas(sas));
                }
            }
            VerificationRequestState::Done => {
                log.send_modify(|log| log.outcomes.push((flow_id, PeerOutcome::Done)));
                return;
            }
            VerificationRequestState::Cancelled(info) => {
                let outcome = PeerOutcome::Cancelled(info.cancel_code().clone());
                log.send_modify(|log| log.outcomes.push((flow_id, outcome)));
                return;
            }
            _ => {}
        }
        state = changes.next().await;
    }
}

async fn follow_sas(sas: SasVerification) {
    let mut changes = sas.changes();
    while let Some(state) = changes.next().await {
        match state {
            SasState::KeysExchanged { .. } => {
                let _ = sas.confirm().await;
            }
            SasState::Done { .. } | SasState::Cancelled(_) => return,
            _ => {}
        }
    }
}

/// Logs Meteor in through the hub like the login page does, as `device_id`.
///
/// The app data directory lives as long as the returned guard.
#[must_use]
pub(in crate::client) async fn login_meteor(
    homeserver: &str,
    user_id: &UserId,
    device_id: &str,
) -> ScratchDir {
    let dir = scratch_dir("sas");
    configure_app_data_dir(dir.to_string_lossy().into_owned()).await;
    let response = login_as_device(
        homeserver.to_owned(),
        user_id.to_string(),
        PASSWORD.to_owned(),
        Some(device_id),
        None,
    )
    .await;
    if let Some(error) = response.error {
        panic!("Meteor login failed: {}", error.message);
    }
    meteor_client()
        .await
        .encryption()
        .wait_for_e2ee_initialization_tasks()
        .await;
    dir
}

pub(in crate::client) async fn meteor_client() -> Arc<Client> {
    match current_client().await {
        Ok(client) => client,
        Err(error) => panic!("no Meteor client: {}", error.message),
    }
}

pub(super) async fn wait_for_device_on_meteor(user_id: &UserId, device_id: &str) {
    let client = meteor_client().await;
    within("the peer's device on Meteor", async {
        loop {
            // Only devices of tracked users are downloaded by the sync.
            let _ = client.encryption().request_user_identity(user_id).await;
            if let Ok(Some(_)) = client
                .encryption()
                .get_device(user_id, device_id.into())
                .await
            {
                return;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    })
    .await;
}

fn meteor_flow_of(
    status: &VerificationStatusResponse,
    flow_id: &str,
) -> Option<VerificationFlowData> {
    status
        .flows
        .iter()
        .find(|flow| flow.flow_id == flow_id)
        .cloned()
}

/// The status snapshot is a plain read, so polling it is safe.
async fn wait_for_meteor_flow(
    flow_id: &str,
    state: VerificationFlowStateData,
) -> VerificationFlowData {
    within(&format!("Meteor's flow to be {state:?}"), async {
        loop {
            let status = current_verification_status().await;
            if let Some(flow) = meteor_flow_of(&status, flow_id) {
                if flow.state == state {
                    return flow;
                }
                if matches!(flow.state, VerificationFlowStateData::Cancelled) {
                    let reason = flow.cancellation.map(|c| (c.cancelled_by_us, c.reason));
                    let flows = status
                        .flows
                        .iter()
                        .map(|flow| (flow.flow_id.clone(), flow.device_id.clone(), flow.we_started, flow.state))
                        .collect::<Vec<_>>();
                    panic!("Meteor's flow was cancelled while waiting for {state:?}: {reason:?}; flows: {flows:?}");
                }
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await
}

/// Compares the emoji, confirms them, and checks both sides finish.
pub(super) async fn meteor_completes(peer: &Peer, user_id: &UserId, flow_id: &str) {
    let flow = wait_for_meteor_flow(flow_id, VerificationFlowStateData::ReadyToCompare).await;
    assert_eq!(flow.emojis.len(), 7);
    if let Err(error) = confirm_sas_verification(user_id.to_string(), flow_id.to_owned()).await {
        panic!("confirming failed: {}", error.message);
    }
    wait_for_meteor_flow(flow_id, VerificationFlowStateData::Done).await;
    assert_eq!(peer.wait_for_outcome(flow_id).await, PeerOutcome::Done);
    dismiss_sas_verification(user_id.to_string(), flow_id.to_owned()).await;
    assert!(meteor_flow_of(&current_verification_status().await, flow_id).is_none());
}

/// One account, a peer device and a Meteor device, both knowing each other.
pub(super) async fn self_verification_setup(
    peer_device: &str,
    meteor_device: &str,
    behaviour: PeerBehaviour,
) -> (OwnedUserId, Peer, ScratchDir) {
    let homeserver = homeserver();
    let user_id = register(&homeserver, &format!("sas-{}", nonce())).await;
    let peer = Peer::login(&homeserver, &user_id, peer_device, behaviour).await;
    let app = login_meteor(&homeserver, &user_id, meteor_device).await;
    wait_for_device_on_meteor(&user_id, peer_device).await;
    peer.wait_for_device(&user_id, meteor_device).await;
    (user_id, peer, app)
}

async fn meteor_requests_self_verification(peer_device: &str) {
    let (user_id, peer, _app) = self_verification_setup(peer_device, "MMMMMETEOR", ELEMENT_X).await;
    let flow_id = match start_sas_verification(peer_device.to_owned()).await {
        Ok(flow_id) => flow_id,
        Err(error) => panic!("starting failed: {}", error.message),
    };
    let flow = match meteor_flow_of(&current_verification_status().await, &flow_id) {
        Some(flow) => flow,
        None => panic!("the requested flow is not listed"),
    };
    assert!(flow.we_started && flow.is_self_verification);
    meteor_completes(&peer, &user_id, &flow_id).await;
}

#[tokio::test]
#[ignore = "needs a homeserver, see the module docs"]
async fn meteor_requests_self_verification_and_peer_start_wins() {
    meteor_requests_self_verification("AAAAPEER").await;
}

#[tokio::test]
#[ignore = "needs a homeserver, see the module docs"]
async fn meteor_requests_self_verification_and_own_start_wins() {
    meteor_requests_self_verification("ZZZZPEER").await;
}

async fn peer_requests_self_verification(peer_device: &str) {
    let (user_id, peer, _app) = self_verification_setup(peer_device, "MMMMMETEOR", ELEMENT_X).await;
    let flow_id = peer.verify_device("MMMMMETEOR").await;
    let flow = wait_for_meteor_flow(&flow_id, VerificationFlowStateData::Requested).await;
    assert!(!flow.we_started);
    assert_eq!(flow.device_id, peer_device);
    if let Err(error) = accept_sas_verification(user_id.to_string(), flow_id.clone()).await {
        panic!("accepting failed: {}", error.message);
    }
    meteor_completes(&peer, &user_id, &flow_id).await;
}

#[tokio::test]
#[ignore = "needs a homeserver, see the module docs"]
async fn peer_requests_self_verification_and_peer_start_wins() {
    peer_requests_self_verification("AAAAPEER").await;
}

#[tokio::test]
#[ignore = "needs a homeserver, see the module docs"]
async fn peer_requests_self_verification_and_own_start_wins() {
    peer_requests_self_verification("ZZZZPEER").await;
}

/// User IDs decide in-room collisions, so the account names are ordered.
async fn meteor_requests_user_verification(meteor_name: &str, peer_name: &str) {
    let homeserver = homeserver();
    let nonce = nonce();
    let meteor_user = register(&homeserver, &format!("{meteor_name}-{nonce}")).await;
    let peer_user = register(&homeserver, &format!("{peer_name}-{nonce}")).await;
    let peer = Peer::login(&homeserver, &peer_user, "PEERDEVICE", ELEMENT_X).await;
    let _app = login_meteor(&homeserver, &meteor_user, "METEORDEVICE").await;
    let client = meteor_client().await;
    let room = match client.create_dm(&peer_user).await {
        Ok(room) => room,
        Err(error) => panic!("creating the DM failed: {error:?}"),
    };
    // Joining by ID keeps the setup off the peer's sync, which can sit out a
    // poll as described at STEP_LIMIT.
    if let Err(error) = peer.client.join_room_by_id(room.room_id()).await {
        panic!("the peer could not join the DM: {error:?}");
    }
    within("the peer to join the DM", async {
        loop {
            if let Ok(Some(member)) = room.get_member_no_sync(&peer_user).await
                && *member.membership() == MembershipState::Join
            {
                return;
            }
            let _ = room.sync_members().await;
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    })
    .await;
    wait_for_device_on_meteor(&peer_user, "PEERDEVICE").await;
    peer.wait_for_device(&meteor_user, "METEORDEVICE").await;

    let flow_id = match start_user_verification(peer_user.to_string()).await {
        Ok(flow_id) => flow_id,
        Err(error) => panic!("starting failed: {}", error.message),
    };
    let identity_reports = || {
        posted_events_for_tests("user_identities_changed")
            .iter()
            .filter(|changes| {
                changes["userIds"]
                    .as_array()
                    .is_some_and(|ids| ids.iter().any(|id| id == peer_user.as_str()))
            })
            .count()
    };
    let reports_before = identity_reports();
    meteor_completes(&peer, &peer_user, &flow_id).await;
    within("the peer's identity to count as verified", async {
        while user_verification_status(peer_user.to_string()).await.status
            != UserVerificationStatusData::Verified
        {
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    })
    .await;
    within("user_identities_changed for the peer", async {
        while identity_reports() == reports_before {
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await;
}

#[tokio::test]
#[ignore = "needs a homeserver, see the module docs"]
async fn meteor_requests_user_verification_and_peer_start_wins() {
    meteor_requests_user_verification("b-meteor", "a-peer").await;
}

#[tokio::test]
#[ignore = "needs a homeserver, see the module docs"]
async fn meteor_requests_user_verification_and_own_start_wins() {
    meteor_requests_user_verification("a-meteor", "b-peer").await;
}

#[tokio::test]
#[ignore = "needs a homeserver, see the module docs"]
async fn cancelling_a_request_tells_the_peer() {
    let silent = PeerBehaviour {
        accepts_requests: false,
        ..ELEMENT_X
    };
    let (user_id, peer, _app) = self_verification_setup("AAAAPEER", "MMMMMETEOR", silent).await;
    let flow_id = match start_sas_verification("AAAAPEER".to_owned()).await {
        Ok(flow_id) => flow_id,
        Err(error) => panic!("starting failed: {}", error.message),
    };
    assert_eq!(peer.wait_for_request().await, flow_id);
    cancel_sas_verification(user_id.to_string(), flow_id.clone()).await;

    assert_eq!(
        peer.wait_for_outcome(&flow_id).await,
        PeerOutcome::Cancelled(CancelCode::User)
    );
    let flow = wait_for_meteor_flow(&flow_id, VerificationFlowStateData::Cancelled).await;
    let cancelled_by_us = flow.cancellation.is_some_and(|c| c.cancelled_by_us);
    assert!(cancelled_by_us);
}

/// Against a peer that never starts, like Element Web, the accepted request
/// waits until the user starts the comparison.
#[tokio::test]
#[ignore = "needs a homeserver, see the module docs"]
async fn accepted_request_waits_until_the_user_starts() {
    let hesitant = PeerBehaviour {
        starts_sas: false,
        ..ELEMENT_X
    };
    let (user_id, peer, _app) = self_verification_setup("AAAAPEER", "MMMMMETEOR", hesitant).await;
    let flow_id = peer.verify_device("MMMMMETEOR").await;
    wait_for_meteor_flow(&flow_id, VerificationFlowStateData::Requested).await;
    if let Err(error) = accept_sas_verification(user_id.to_string(), flow_id.clone()).await {
        panic!("accepting failed: {}", error.message);
    }
    let flow = wait_for_meteor_flow(&flow_id, VerificationFlowStateData::Ready).await;
    assert!(flow.can_start);
    assert!(!peer.log.borrow().transitioned.contains(&flow_id));

    if let Err(error) = start_sas_comparison(user_id.to_string(), flow_id.clone()).await {
        panic!("starting failed: {}", error.message);
    }
    meteor_completes(&peer, &user_id, &flow_id).await;
}

/// The SDK cancels every request with a user once a second one arrives; each
/// flow keeps its own slot and reports that outcome instead of one silently
/// replacing the other.
#[tokio::test]
#[ignore = "needs a homeserver, see the module docs"]
async fn concurrent_requests_keep_their_own_slots() {
    let homeserver = homeserver();
    let user_id = register(&homeserver, &format!("sas-{}", nonce())).await;
    let silent = PeerBehaviour {
        accepts_requests: false,
        ..ELEMENT_X
    };
    let first = Peer::login(&homeserver, &user_id, "AAAAFIRST", silent.clone()).await;
    let second = Peer::login(&homeserver, &user_id, "AAAASECOND", silent).await;
    let _app = login_meteor(&homeserver, &user_id, "MMMMMETEOR").await;
    wait_for_device_on_meteor(&user_id, "AAAAFIRST").await;
    wait_for_device_on_meteor(&user_id, "AAAASECOND").await;
    first.wait_for_device(&user_id, "MMMMMETEOR").await;
    second.wait_for_device(&user_id, "MMMMMETEOR").await;

    let first_flow = first.verify_device("MMMMMETEOR").await;
    wait_for_meteor_flow(&first_flow, VerificationFlowStateData::Requested).await;
    let second_flow = second.verify_device("MMMMMETEOR").await;

    for (peer, flow_id) in [(&first, &first_flow), (&second, &second_flow)] {
        let flow = within("both flows to end", async {
            loop {
                let status = current_verification_status().await;
                if let Some(flow) = meteor_flow_of(&status, flow_id)
                    && flow.state == VerificationFlowStateData::Cancelled
                {
                    return flow;
                }
                tokio::time::sleep(Duration::from_millis(50)).await;
            }
        })
        .await;
        assert!(flow.cancellation.is_some());
        assert!(matches!(
            peer.wait_for_outcome(flow_id).await,
            PeerOutcome::Cancelled(_)
        ));
    }
}
