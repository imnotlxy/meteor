//! Emoji (SAS) verification flows, driven by the state of their verification
//! request.
//!
//! Every flow has its own slot, keyed by the other user and the flow ID, so
//! concurrent flows never overwrite each other. One task per flow follows the
//! request's `changes()` and its current SAS. When both sides start SAS the
//! SDK keeps one of the starts and the request transitions again, and the
//! task switches to whichever SAS the SDK kept.
//!
//! Only the requester starts on its own. The SDK cancels both sides when a
//! start is created after the other side's start was processed, so it must
//! start before processing anything the other side sent after its ready
//! event: the requester starts from the ready event's handler, which the sync
//! runs before it processes its next response. The accepter has no such
//! point: its start would have to wait for the SDK to read the identity store
//! while the sync may process the other side's start. So it waits for the
//! other side to start, which Element X does on its own, and starts only when
//! the user asks (for peers like Element Web that wait as well), accepting
//! that a start the other side sends at that very moment cancels both.
//!
//! The flows belong to the session that tracked them. Every write names the
//! session it was made for and is dropped once that session has ended, and
//! ending a session stops every flow task, so neither a request of an ended
//! account nor its client outlives the session. Finished flows stay in the
//! snapshot until the UI dismisses them, so their outcome cannot be missed.

use crate::client::session::lifecycle::own_user_id;
use crate::client::session::registry::{self, Session, SessionGuard, SessionLocal};
use std::future::Future;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Weak};

use futures_util::{Stream, StreamExt};
use matrix_sdk::{
    Client, Room,
    encryption::verification::{
        CancelInfo, SasState, SasVerification, VerificationRequest, VerificationRequestState,
    },
    ruma::{
        DeviceId, OwnedUserId, UserId,
        events::{
            key::verification::{
                VerificationMethod,
                cancel::CancelCode,
                ready::{OriginalSyncKeyVerificationReadyEvent, ToDeviceKeyVerificationReadyEvent},
                request::ToDeviceKeyVerificationRequestEvent,
            },
            room::message::{MessageType, OriginalSyncRoomMessageEvent},
        },
    },
};

use super::{current_client, emit_verification_status};
use crate::client::{
    encryption::verification_sync::keep_verification_room_subscribed,
    session::{
        lifecycle::{check_issuing_session, check_session, current_session, issuing_session},
        sync::tasks_of_session,
        tasks::SessionTasks,
    },
};
use crate::dto::{
    VerificationCancelCodeData, VerificationCancellationData, VerificationEmojiData,
    VerificationFlowData, VerificationFlowStateData,
};
use crate::error::{ErrorCode, HubError, HubResult};

#[derive(Clone)]
struct Flow {
    /// Tells a flow's task apart from a later one under the same key, e.g.
    /// after switching accounts.
    id: u64,
    user_id: OwnedUserId,
    flow_id: String,
    /// The device the request names before the other side answers.
    device_hint: String,
    request: VerificationRequest,
    sas: Option<SasVerification>,
    /// Whether the user said the emoji differ. The SDK sends the same
    /// mismatched-SAS cancel when its own MAC check fails, which must not be
    /// shown as the user's report.
    reported_mismatch: bool,
    outcome: Option<FlowOutcome>,
}

#[derive(Clone)]
enum FlowOutcome {
    Done,
    Cancelled(VerificationCancellationData),
}

struct FlowTable {
    /// The session the flows belong to.
    session: u64,
    flows: Vec<Flow>,
}

impl FlowTable {
    /// The flows of `session`, the current one. Checked under the table's
    /// lock: a session is replaced before its flows are cleared, which takes
    /// the lock, so whatever passes here is cleared with its session.
    fn of_session(&mut self, session: u64) -> HubResult<&mut Vec<Flow>> {
        check_session(Some(session))?;
        if self.session != session {
            self.reset(session);
        }
        Ok(&mut self.flows)
    }

    /// The flows of the current session, without changing anything.
    fn current(&self) -> &[Flow] {
        if self.session == current_session() {
            &self.flows
        } else {
            &[]
        }
    }

    fn reset(&mut self, session: u64) {
        self.flows.clear();
        self.session = session;
    }
}

static FLOWS: SessionLocal<parking_lot::Mutex<FlowTable>> = SessionLocal::new(|| {
    parking_lot::Mutex::new(FlowTable {
        session: current_session(),
        flows: Vec::new(),
    })
});
/// Process-wide: flow ids Dart holds must not repeat across sessions.
static NEXT_FLOW_ID: AtomicU64 = AtomicU64::new(0);

fn flow_table() -> SessionGuard<FlowTable> {
    FLOWS.current().lock_arc()
}

fn find_flow(user_id: &str, flow_id: &str) -> Option<Flow> {
    flow_table()
        .current()
        .iter()
        .find(|flow| flow.user_id.as_str() == user_id && flow.flow_id == flow_id)
        .cloned()
}

fn update_flow(id: u64, update: impl FnOnce(&mut Flow)) -> bool {
    let mut table = flow_table();
    let Ok(flows) = table.of_session(current_session()) else {
        return false;
    };
    match flows.iter_mut().find(|flow| flow.id == id) {
        Some(flow) => {
            update(flow);
            true
        }
        None => false,
    }
}

/// Runs once the ended session has been replaced, so no write made for it
/// can land afterwards.
pub(super) fn clear_sas_flows(ended: &Session) {
    FLOWS.of(ended).lock().reset(current_session());
}

/// The session the running command was issued in, read before it awaits
/// anything.
fn command_session() -> u64 {
    issuing_session().unwrap_or_else(current_session)
}

/// Registered once `client` has been installed, so the handlers belong to its
/// session.
pub(super) fn register_sas_request_handlers(client: &Client) {
    let running = registry::running();
    let session = running.id();
    // Weak: these stay on the client, which the session holds in turn.
    let owner = Arc::downgrade(&running);
    client.add_event_handler({
        let owner = owner.clone();
        move |event: ToDeviceKeyVerificationRequestEvent, client: Client| {
            in_session(owner.clone(), async move {
                let flow_id = event.content.transaction_id.to_string();
                let device_id = event.content.from_device.to_string();
                track_incoming_request(session, client, event.sender, device_id, flow_id).await;
            })
        }
    });
    client.add_event_handler({
        let owner = owner.clone();
        move |event: OriginalSyncRoomMessageEvent, _room: Room, client: Client| {
            in_session(owner.clone(), async move {
                let MessageType::VerificationRequest(content) = &event.content.msgtype else {
                    return;
                };
                if Some(content.to.as_ref()) != client.user_id()
                    || Some(&*event.sender) == client.user_id()
                {
                    return;
                }
                let device_id = content.from_device.to_string();
                let flow_id = event.event_id.to_string();
                track_incoming_request(session, client, event.sender, device_id, flow_id).await;
            })
        }
    });
    client.add_event_handler({
        let owner = owner.clone();
        move |event: ToDeviceKeyVerificationReadyEvent, client: Client| {
            in_session(owner.clone(), async move {
                let flow_id = event.content.transaction_id.to_string();
                start_own_request(session, client, event.sender, flow_id).await;
            })
        }
    });
    client.add_event_handler(
        move |event: OriginalSyncKeyVerificationReadyEvent, client: Client| {
            in_session(owner.clone(), async move {
                let flow_id = event.content.relates_to.event_id.to_string();
                start_own_request(session, client, event.sender, flow_id).await;
            })
        },
    );
}

async fn in_session(owner: Weak<Session>, handler: impl Future<Output = ()>) {
    if let Some(session) = owner.upgrade() {
        registry::run_in(session, handler).await;
    }
}

/// Must run inside the event handler, not a spawned task: an other side's
/// start that came in the same response has already made the request
/// transition, and one in a later response waits until our start is out.
async fn start_own_request(session: u64, client: Client, user_id: OwnedUserId, flow_id: String) {
    if check_session(Some(session)).is_err() {
        return;
    }
    let Some(request) = client
        .encryption()
        .get_verification_request(&user_id, &flow_id)
        .await
    else {
        return;
    };
    if !request.we_started() {
        return;
    }
    if let Err(error) = start_sas_if_ready(&request).await {
        match find_flow(user_id.as_str(), &flow_id) {
            Some(flow) => fail_flow(flow.id, &request, error).await,
            None => {
                let _ = request.cancel().await;
            }
        }
    }
}

/// Event handlers run once the SDK has processed the sync response, so the
/// request either exists by now or the SDK chose to ignore it (too old, sent
/// by this device, or from a device it does not know).
async fn track_incoming_request(
    session: u64,
    client: Client,
    user_id: OwnedUserId,
    device_id: String,
    flow_id: String,
) {
    if let Some(request) = client
        .encryption()
        .get_verification_request(&user_id, &flow_id)
        .await
    {
        let _ = track_request(session, user_id, device_id, request).await;
    }
}

/// A request the SDK already cancelled is still tracked: a second request
/// from the same user makes the SDK cancel both on arrival, and the user
/// should see why rather than the request never showing up. Fails once
/// `session` has ended.
async fn track_request(
    session: u64,
    user_id: OwnedUserId,
    device_hint: String,
    request: VerificationRequest,
) -> HubResult<()> {
    if request.is_done() {
        return Ok(());
    }
    let flow_id = request.flow_id().to_owned();
    let tasks = session_tasks(session)?;
    let flow = {
        let mut table = flow_table();
        let flows = table.of_session(session)?;
        if flows
            .iter()
            .any(|flow| flow.user_id == user_id && flow.flow_id == flow_id)
        {
            return Ok(());
        }
        let flow = Flow {
            id: NEXT_FLOW_ID.fetch_add(1, Ordering::Relaxed),
            user_id,
            flow_id,
            device_hint,
            request,
            sas: None,
            reported_mismatch: false,
            outcome: None,
        };
        flows.push(flow.clone());
        flow
    };
    keep_verification_room_subscribed(session, &flow.request).await;
    tasks.spawn(drive_flow(flow.id, flow.request));
    emit_verification_status().await;
    Ok(())
}

/// The flow tasks are tasks of their session, so ending it drops them and
/// waits until they are gone, even mid-way through accepting or cancelling.
fn session_tasks(session: u64) -> HubResult<SessionTasks> {
    tasks_of_session(session).ok_or_else(|| {
        HubError::new(
            ErrorCode::SessionEnded,
            "The verification's session has ended",
        )
    })
}

/// Follows one flow until it ends, its slot is cleared or its session ends.
async fn drive_flow(id: u64, request: VerificationRequest) {
    #[cfg(test)]
    let _running = RunningFlowTask::enter();
    let mut request_changes = request.changes();
    loop {
        // The streamed states can lag behind; act on the current one. Each
        // transition may hand over another SAS, so it is looked up afresh and
        // subscribed to before its state is read.
        let request_state = request.state();
        let sas = match &request_state {
            VerificationRequestState::Transitioned { verification, .. } => {
                verification.clone().sas()
            }
            _ => None,
        };
        let mut sas_changes = sas.as_ref().map(SasVerification::changes);
        match (&request_state, &sas) {
            (VerificationRequestState::Transitioned { .. }, Some(sas)) => {
                update_flow(id, |flow| flow.sas = Some(sas.clone()));
                if let Err(error) = accept_sas_if_started(sas).await {
                    fail_flow(id, &request, error).await;
                }
            }
            (VerificationRequestState::Transitioned { .. }, None) => {
                let error = HubError::new(
                    ErrorCode::Unsupported,
                    "The other device chose an unsupported verification method",
                );
                fail_flow(id, &request, error).await;
            }
            (VerificationRequestState::Done, _) => finish_flow(id, FlowOutcome::Done),
            (VerificationRequestState::Cancelled(info), _) => {
                finish_flow(id, FlowOutcome::Cancelled(cancellation(id, &request, info)));
            }
            _ => {}
        }
        if let Some(sas) = &sas {
            if sas.is_done() {
                finish_flow(id, FlowOutcome::Done);
            } else if let Some(info) = sas.cancel_info() {
                finish_flow(
                    id,
                    FlowOutcome::Cancelled(cancellation(id, &request, &info)),
                );
            }
        }

        let Some(is_over) = flow_is_over(id) else {
            return;
        };
        emit_verification_status().await;
        if is_over {
            return;
        }

        tokio::select! {
            change = request_changes.next() => {
                if change.is_none() {
                    return;
                }
            }
            Some(_) = next_sas_change(&mut sas_changes) => {}
        }
    }
}

/// Counts the flow tasks running, so tests can wait for them to stop. Counts
/// the tasks of every session, since tests wait for those of an ended one.
#[cfg(test)]
pub(super) static RUNNING_FLOW_TASKS: std::sync::LazyLock<tokio::sync::watch::Sender<usize>> =
    std::sync::LazyLock::new(|| tokio::sync::watch::Sender::new(0));

#[cfg(test)]
struct RunningFlowTask;

#[cfg(test)]
impl RunningFlowTask {
    fn enter() -> Self {
        RUNNING_FLOW_TASKS.send_modify(|running| *running += 1);
        Self
    }
}

#[cfg(test)]
impl Drop for RunningFlowTask {
    fn drop(&mut self) {
        RUNNING_FLOW_TASKS.send_modify(|running| *running -= 1);
    }
}

async fn next_sas_change(
    changes: &mut Option<impl Stream<Item = SasState> + Unpin>,
) -> Option<SasState> {
    match changes {
        Some(changes) => changes.next().await,
        None => std::future::pending().await,
    }
}

/// `None` once the slot is gone.
fn flow_is_over(id: u64) -> Option<bool> {
    flow_table()
        .current()
        .iter()
        .find(|flow| flow.id == id)
        .map(|flow| flow.outcome.is_some())
}

fn finish_flow(id: u64, outcome: FlowOutcome) {
    let mut finished = false;
    update_flow(id, |flow| {
        if flow.outcome.is_none() {
            flow.outcome = Some(outcome.clone());
            finished = true;
        }
    });
    if finished && matches!(outcome, FlowOutcome::Done) {
        super::spawn_active_timeline_decryption_retry();
    }
}

/// Ends a flow that cannot continue because of a local error and cancels the
/// request, so neither side keeps waiting.
async fn fail_flow(id: u64, request: &VerificationRequest, error: HubError) {
    finish_flow(
        id,
        FlowOutcome::Cancelled(VerificationCancellationData {
            user_id: request.other_user_id().to_string(),
            flow_id: request.flow_id().to_owned(),
            is_self_verification: request.is_self_verification(),
            cancelled_by_us: true,
            code: VerificationCancelCodeData::Failed,
            reason: error.message,
        }),
    );
    let _ = request.cancel().await;
}

/// Ends a tracked flow that cannot continue for a reason found outside it,
/// such as a gap in its room's timeline; the caller cancels the request.
pub(in crate::client) async fn report_verification_failure(
    user_id: &str,
    flow_id: &str,
    is_self_verification: bool,
    error: String,
) {
    let Some(flow) = find_flow(user_id, flow_id) else {
        return;
    };
    finish_flow(
        flow.id,
        FlowOutcome::Cancelled(VerificationCancellationData {
            user_id: user_id.to_owned(),
            flow_id: flow_id.to_owned(),
            is_self_verification,
            cancelled_by_us: true,
            code: VerificationCancelCodeData::Failed,
            reason: error,
        }),
    );
    emit_verification_status().await;
}

fn cancellation(
    id: u64,
    request: &VerificationRequest,
    info: &CancelInfo,
) -> VerificationCancellationData {
    let reported_mismatch = flow_table()
        .current()
        .iter()
        .any(|flow| flow.id == id && flow.reported_mismatch);
    VerificationCancellationData {
        user_id: request.other_user_id().to_string(),
        flow_id: request.flow_id().to_owned(),
        is_self_verification: request.is_self_verification(),
        cancelled_by_us: info.cancelled_by_us(),
        code: our_cancel_code_data(
            info.cancel_code(),
            info.cancelled_by_us(),
            reported_mismatch,
        ),
        reason: info.reason().to_owned(),
    }
}

/// A mismatched-SAS cancel we sent without the user's report comes from the
/// SDK's MAC check, so it is shown as the keys disagreeing.
pub(super) fn our_cancel_code_data(
    code: &CancelCode,
    cancelled_by_us: bool,
    reported_mismatch: bool,
) -> VerificationCancelCodeData {
    match code {
        CancelCode::MismatchedSas if cancelled_by_us && !reported_mismatch => {
            VerificationCancelCodeData::KeyMismatch
        }
        _ => cancel_code_data(code),
    }
}

/// Only a request that is still ready is started (see the module docs). The
/// state is read right before the call, with no await in between.
async fn start_sas_if_ready(request: &VerificationRequest) -> HubResult<()> {
    let VerificationRequestState::Ready { their_methods, .. } = request.state() else {
        return Ok(());
    };
    if !their_methods.contains(&VerificationMethod::SasV1) {
        return Err(HubError::new(
            ErrorCode::Unsupported,
            "The other device does not support emoji verification",
        ));
    }
    request
        .start_sas()
        .await
        .map_err(|e| HubError::sdk("Failed to start emoji verification", &e))?;
    Ok(())
}

/// Accepts the other side's start; our own SAS waits for them instead.
async fn accept_sas_if_started(sas: &SasVerification) -> HubResult<()> {
    if matches!(sas.state(), SasState::Started { .. }) {
        sas.accept()
            .await
            .map_err(|e| HubError::sdk("Failed to accept emoji verification", &e))?;
    }
    Ok(())
}

pub async fn start_sas_verification(device_id: String) -> HubResult<String> {
    let session = command_session();
    let client = current_client().await?;
    let user_id = own_user_id(&client)?.to_owned();
    let parsed_device_id: &DeviceId = device_id.as_str().into();
    let Some(device) = client
        .encryption()
        .get_device(&user_id, parsed_device_id)
        .await
        .map_err(|e| HubError::sdk("Failed to load device", &e))?
    else {
        return Err(HubError::not_found("Device not found"));
    };

    let request = device
        .request_verification_with_methods(vec![VerificationMethod::SasV1])
        .await
        .map_err(|e| HubError::sdk("Failed to request verification", &e))?;
    let flow_id = request.flow_id().to_owned();
    track_request(session, user_id, device_id, request).await?;
    Ok(flow_id)
}

pub async fn start_user_verification(user_id: String) -> HubResult<String> {
    let session = command_session();
    let client = current_client().await?;
    let parsed_user_id = UserId::parse(user_id.as_str())
        .map_err(|e| HubError::invalid(format!("Invalid user id: {e}")))?;
    let Some(identity) = client
        .encryption()
        .request_user_identity(&parsed_user_id)
        .await
        .map_err(|e| HubError::sdk("Failed to load user identity", &e))?
    else {
        return Err(HubError::not_found(
            "This user does not have an encryption identity",
        ));
    };

    let request = identity
        .request_verification_with_methods(vec![VerificationMethod::SasV1])
        .await
        .map_err(|e| HubError::sdk("Failed to request verification", &e))?;
    let flow_id = request.flow_id().to_owned();
    track_request(session, parsed_user_id, String::new(), request).await?;
    Ok(flow_id)
}

fn flow_of_issuing_session(user_id: &str, flow_id: &str) -> HubResult<Flow> {
    let flow = find_flow(user_id, flow_id);
    // A flow of another account was never shown for this command to act on.
    check_issuing_session()?;
    flow.ok_or_else(|| HubError::not_found("The verification is no longer active"))
}

/// Accepts an incoming request and waits for the other side to start SAS
/// (see the module docs).
pub async fn accept_sas_verification(user_id: String, flow_id: String) -> HubResult<()> {
    let session = command_session();
    let flow = flow_of_issuing_session(&user_id, &flow_id)?;
    flow.request
        .accept_with_methods(vec![VerificationMethod::SasV1])
        .await
        .map_err(|e| HubError::sdk("Failed to accept verification request", &e))?;
    // The subscription taken when the request was tracked may have ended with
    // an earlier sync session.
    keep_verification_room_subscribed(session, &flow.request).await;
    emit_verification_status().await;
    Ok(())
}

/// Starts SAS on an accepted request the other side has not started, at the
/// user's request (see the module docs). A start of the other side that was
/// already on its way either replaces ours, which the flow follows, or makes
/// the SDK cancel both.
pub async fn start_sas_comparison(user_id: String, flow_id: String) -> HubResult<()> {
    let flow = flow_of_issuing_session(&user_id, &flow_id)?;
    if let Err(error) = start_sas_if_ready(&flow.request).await {
        fail_flow(flow.id, &flow.request, error.clone()).await;
        emit_verification_status().await;
        return Err(error);
    }
    Ok(())
}

/// Declines, withdraws or aborts the flow at whatever stage it is; the other
/// side is told either way.
pub async fn cancel_sas_verification(user_id: String, flow_id: String) {
    let Ok(flow) = flow_of_issuing_session(&user_id, &flow_id) else {
        return;
    };
    let _ = flow.request.cancel().await;
}

fn sas_of_issuing_session(user_id: &str, flow_id: &str) -> HubResult<SasVerification> {
    flow_of_issuing_session(user_id, flow_id)?
        .sas
        .ok_or_else(|| HubError::not_found("No active emoji verification"))
}

pub async fn confirm_sas_verification(user_id: String, flow_id: String) -> HubResult<()> {
    sas_of_issuing_session(&user_id, &flow_id)?
        .confirm()
        .await
        .map_err(|e| HubError::sdk("Failed to confirm verification", &e))
}

pub async fn mismatch_sas_verification(user_id: String, flow_id: String) -> HubResult<()> {
    let flow = flow_of_issuing_session(&user_id, &flow_id)?;
    let sas = flow
        .sas
        .ok_or_else(|| HubError::not_found("No active emoji verification"))?;
    // Marked before sending: the flow task may see the cancel before this
    // call returns.
    update_flow(flow.id, |flow| flow.reported_mismatch = true);
    sas.mismatch()
        .await
        .map_err(|e| HubError::sdk("Failed to report mismatching emoji", &e))
}

/// Forgets a finished flow once the UI has shown its outcome.
pub async fn dismiss_sas_verification(user_id: String, flow_id: String) {
    if check_issuing_session().is_err() {
        return;
    }
    let dismissed = {
        let mut table = flow_table();
        let Ok(flows) = table.of_session(current_session()) else {
            return;
        };
        let before = flows.len();
        flows.retain(|flow| {
            flow.outcome.is_none() || flow.user_id.as_str() != user_id || flow.flow_id != flow_id
        });
        flows.len() != before
    };
    if dismissed {
        emit_verification_status().await;
    }
}

/// Reads the flows without changing them.
pub(in crate::client) fn current_sas_flows() -> Vec<VerificationFlowData> {
    flow_table().current().iter().map(flow_data).collect()
}

fn flow_data(flow: &Flow) -> VerificationFlowData {
    let request_state = flow.request.state();
    let device_id = match (&flow.sas, &request_state) {
        (Some(sas), _) => sas.other_device().device_id().to_string(),
        (
            None,
            VerificationRequestState::Requested {
                other_device_data, ..
            }
            | VerificationRequestState::Ready {
                other_device_data, ..
            },
        ) => other_device_data.device_id().to_string(),
        _ => flow.device_hint.clone(),
    };
    let (state, cancellation) = match &flow.outcome {
        Some(FlowOutcome::Done) => (VerificationFlowStateData::Done, None),
        Some(FlowOutcome::Cancelled(cancellation)) => (
            VerificationFlowStateData::Cancelled,
            Some(cancellation.clone()),
        ),
        None => (live_state(flow.sas.as_ref(), &request_state), None),
    };
    let emojis = match (&state, &flow.sas) {
        (
            VerificationFlowStateData::ReadyToCompare | VerificationFlowStateData::Confirmed,
            Some(sas),
        ) => sas
            .emoji()
            .map(|emojis| {
                emojis
                    .iter()
                    .map(|emoji| VerificationEmojiData {
                        symbol: emoji.symbol.to_owned(),
                        description: emoji.description.to_owned(),
                    })
                    .collect()
            })
            .unwrap_or_default(),
        _ => Vec::new(),
    };

    let we_started = flow.request.we_started();
    let can_start = flow.outcome.is_none()
        && !we_started
        && matches!(request_state, VerificationRequestState::Ready { .. });

    VerificationFlowData {
        user_id: flow.user_id.to_string(),
        device_id,
        flow_id: flow.flow_id.clone(),
        we_started,
        can_start,
        is_self_verification: flow.request.is_self_verification(),
        state,
        emojis,
        cancellation,
    }
}

/// The task records the outcome as soon as either object ends, so the
/// terminal states only show up here in the instant before it does.
fn live_state(
    sas: Option<&SasVerification>,
    request_state: &VerificationRequestState,
) -> VerificationFlowStateData {
    if let Some(sas) = sas {
        return match sas.state() {
            SasState::Created { .. } | SasState::Started { .. } | SasState::Accepted { .. } => {
                VerificationFlowStateData::Ready
            }
            SasState::KeysExchanged { .. } => VerificationFlowStateData::ReadyToCompare,
            SasState::Confirmed => VerificationFlowStateData::Confirmed,
            SasState::Done { .. } => VerificationFlowStateData::Done,
            SasState::Cancelled(_) => VerificationFlowStateData::Cancelled,
        };
    }
    match request_state {
        VerificationRequestState::Created { .. } | VerificationRequestState::Requested { .. } => {
            VerificationFlowStateData::Requested
        }
        VerificationRequestState::Ready { .. } | VerificationRequestState::Transitioned { .. } => {
            VerificationFlowStateData::Ready
        }
        VerificationRequestState::Done => VerificationFlowStateData::Done,
        VerificationRequestState::Cancelled(_) => VerificationFlowStateData::Cancelled,
    }
}

pub(super) fn cancel_code_data(code: &CancelCode) -> VerificationCancelCodeData {
    match code {
        CancelCode::User => VerificationCancelCodeData::User,
        CancelCode::Timeout => VerificationCancelCodeData::Timeout,
        CancelCode::UnknownTransaction => VerificationCancelCodeData::UnknownTransaction,
        CancelCode::UnknownMethod => VerificationCancelCodeData::UnknownMethod,
        CancelCode::UnexpectedMessage => VerificationCancelCodeData::UnexpectedMessage,
        CancelCode::KeyMismatch => VerificationCancelCodeData::KeyMismatch,
        CancelCode::UserMismatch => VerificationCancelCodeData::UserMismatch,
        CancelCode::InvalidMessage => VerificationCancelCodeData::InvalidMessage,
        CancelCode::Accepted => VerificationCancelCodeData::Accepted,
        CancelCode::MismatchedCommitment => VerificationCancelCodeData::MismatchedCommitment,
        CancelCode::MismatchedSas => VerificationCancelCodeData::MismatchedSas,
        _ => VerificationCancelCodeData::Other,
    }
}
