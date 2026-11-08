//! This device's part in one room's call: publishing its membership and
//! keeping it alive until it leaves.
//!
//! A membership is a sticky `rtc.member` event where the server makes events
//! sticky, and a `call.member` state event everywhere else, as Element Call
//! reads both in all of its modes (see [`crate::rtc::PublishMode`]). Before
//! it goes out, a delayed leave is scheduled, which the server sends once
//! nobody restarts it in time: a task of its own restarts it every half
//! delay, so that no slow request of the call holds a restart up, for as long
//! as the device is in the call. Quitting in any way that leaves no time to
//! leave still ends the membership then. Once the media is connected, the
//! SFU's JWT service takes over a leave of the long delay it asks for
//! (MSC4195), which goes out when the media drops instead. Handing it over
//! any earlier would send it, as the service waits for the media for no
//! longer than the delay.
//!
//! A server without delayed events still has calls, where a member that
//! drops out stays until its membership runs out.
//!
//! The device joins again only once its own delayed leave was sent, as after
//! it was offline for longer than the delay: the restart finds it gone, or
//! the membership goes missing while the leave is gone. A membership that
//! goes missing while the leave is still pending was ended by someone else,
//! another device of the user or a moderator, which this device keeps to. A
//! slot that closes, or counts as closed, ends the call too.

use super::calls::{Offer, livekit_failure, now};
use super::calls_handover::{self, Handover};
use super::calls_view::OwnStatus;
use super::support::send_state;
use crate::rtc::{
    CALL_MEMBER, CALL_SLOT_ID, CallIntent, DELEGATED_LEAVE_DELAY, DelayedAction, DelayedEvent,
    DelayedEventError, DelayedEventSupport, DelayedLeave, DelayedStateEvent, LEAVE_DELAY,
    LeaveReason, LiveKitError, LiveKitTransport, MEMBERSHIP_LIFETIME, OwnDevice, PublishMode,
    RTC_MEMBER, StickyError, state_join, state_leave, sticky_join, sticky_leave,
};
use crate::runtime::Session;
use meteor_dto::{CallEndReasonData, ErrorCode, HubError, OwnCallStateData};
use ruma::{
    MilliSecondsSinceUnixEpoch, OwnedEventId, OwnedRoomId, OwnedUserId, TransactionId, UInt,
    events::{AnyMessageLikeEventContent, AnyStateEventContent, StateEventType},
    serde::Raw,
};
use serde_json::Value;
use std::{collections::BTreeSet, sync::Arc, time::Duration};
use tokio::{
    sync::{mpsc, oneshot},
    task::JoinHandle,
    time::{Instant, sleep_until},
};

/// What the call of a room is told from outside.
pub(crate) enum Control {
    /// Leave, and say so once the leave is out.
    Leave(oneshot::Sender<()>),
    Intent(CallIntent),
    MediaConnected(oneshot::Sender<Result<(), HubError>>),
    Lease(oneshot::Sender<Option<Lease>>),
    /// What sync brought of the call: whether the membership is among its
    /// members, whether the slot still lets the device be in the call, and
    /// the sticky memberships of this device a process of it that ended
    /// without leaving left behind.
    Membership {
        present: bool,
        may_stay: bool,
        left_behind: Vec<String>,
    },
    /// The delayed leave `id` is gone: the server sent it.
    LeaveSent {
        id: String,
    },
    /// Devices came that the room key the membership went out under may not
    /// have reached.
    NewKeyRecipients,
}

/// What the media of the call connects with.
pub(crate) struct Lease {
    pub(crate) transport: LiveKitTransport,
    pub(crate) member_id: String,
}

/// The call of one room, from joining until it is left.
pub(crate) struct Keeper {
    pub(crate) session: Arc<Session>,
    pub(crate) room_id: OwnedRoomId,
    pub(crate) own_user_id: OwnedUserId,
    pub(crate) device_id: String,
    pub(crate) intent: CallIntent,
    pub(crate) offer: Offer,
    pub(crate) transport: LiveKitTransport,
    pub(crate) control: mpsc::UnboundedSender<Control>,
    /// The sticky memberships of this device in the call when it joined,
    /// which a process before this one left behind.
    pub(crate) left_behind: Vec<String>,
}

/// Restarts a delayed leave every half delay until dropped, and tells the
/// keeper once the server says it is gone.
struct Restarter(JoinHandle<()>);

impl Drop for Restarter {
    fn drop(&mut self) {
        self.0.abort();
    }
}

impl Restarter {
    fn start(keeper: &Keeper, id: String, delay: Duration) -> Self {
        let session = keeper.session.clone();
        let room_id = keeper.room_id.clone();
        let control = keeper.control.clone();
        Self(tokio::spawn(async move {
            let mut restart_at = Instant::now() + delay / 2;
            loop {
                sleep_until(restart_at).await;
                restart_at += delay / 2;
                match session
                    .rtc
                    .delayed
                    .update(&id, DelayedAction::Restart)
                    .await
                {
                    Ok(()) => {}
                    Err(DelayedEventError::NotFound) => {
                        // A keeper gone means the call is over.
                        let _ = control.send(Control::LeaveSent { id });
                        return;
                    }
                    Err(error) => eprintln!(
                        "meteor: restarting the leave of the call of {room_id} failed: {error}"
                    ),
                }
            }
        }))
    }
}

/// The delayed leave of a membership.
struct Delay {
    id: String,
    /// `None` once the JWT service restarts it.
    restarter: Option<Restarter>,
}

/// A membership that is out.
struct Publication {
    mode: PublishMode,
    /// What the notification ringing others into the call refers to.
    event_id: OwnedEventId,
    member_id: String,
    delay: Option<Delay>,
    /// Other delayed leaves of the member that may still end it, which the
    /// device restarts as its own: those of a member it took over, and those
    /// the server couldn't be asked to call off.
    others: Vec<Delay>,
    /// When a state membership began, which it keeps when renewed.
    created: MilliSecondsSinceUnixEpoch,
    renew_at: Instant,
}

/// The member a process of this device before this one left in the call,
/// with those of its delayed leaves that were still pending, restarted now.
struct TakenOver {
    member_id: String,
    leaves: Vec<Delay>,
}

/// What calling off delayed leaves came to.
struct CalledOff {
    /// Those the server couldn't be asked about, restarted still.
    pending: Vec<Delay>,
    /// Whether one was gone already: sent, or called off before.
    gone: bool,
}

fn delay_ids(delays: &[Delay]) -> Vec<String> {
    delays.iter().map(|delay| delay.id.clone()).collect()
}

/// Where the membership stands.
enum Standing {
    Out(Publication),
    /// The membership was lost and couldn't be published again yet.
    Lost {
        previous: Publication,
        retry_at: Instant,
    },
}

impl Standing {
    fn publication(&self) -> &Publication {
        match self {
            Self::Out(publication) => publication,
            Self::Lost { previous, .. } => previous,
        }
    }

    fn into_publication(self) -> Publication {
        match self {
            Self::Out(publication) => publication,
            Self::Lost { previous, .. } => previous,
        }
    }
}

/// What a membership that went missing means.
enum Missing {
    /// The device's own delayed leave was sent.
    LeaveSent,
    /// Someone else ended it while the delayed leave was still pending, or
    /// there is no delayed leave to tell.
    EndedElsewhere,
    /// The server couldn't be asked.
    Unknown,
}

fn later(after: Duration) -> Instant {
    Instant::now() + after
}

pub(super) fn message(content: Value) -> Result<Raw<AnyMessageLikeEventContent>, HubError> {
    serde_json::value::to_raw_value(&content)
        .map(Raw::from_json)
        .map_err(|error| HubError::invalid(error.to_string()))
}

fn state(content: Value) -> Result<Raw<AnyStateEventContent>, HubError> {
    serde_json::value::to_raw_value(&content)
        .map(Raw::from_json)
        .map_err(|error| HubError::invalid(error.to_string()))
}

fn delayed_failure(error: DelayedEventError) -> HubError {
    match error {
        DelayedEventError::Net(error) => error.to_hub("Failed to schedule the leave of the call"),
        DelayedEventError::NotFound => HubError::not_found("The delayed leave is gone"),
        DelayedEventError::Unsupported => HubError::new(
            ErrorCode::Unsupported,
            "The server does not support delayed events",
        ),
        DelayedEventError::Crypto(error) => HubError::new(ErrorCode::Unknown, error.to_string()),
    }
}

fn sticky_failure(error: StickyError) -> HubError {
    match error {
        StickyError::Net(error) => error.to_hub("Failed to join the call"),
        other => HubError::new(ErrorCode::Unknown, other.to_string()),
    }
}

/// How long the leave waits: as MSC4143 recommends, unless the server takes
/// no delay that long.
fn leave_delay(support: DelayedEventSupport) -> Option<Duration> {
    match support {
        DelayedEventSupport::Unsupported => None,
        DelayedEventSupport::Supported { max_delay } => {
            Some(max_delay.map_or(LEAVE_DELAY, |longest| longest.min(LEAVE_DELAY)))
        }
    }
}

/// How long the leave handed to the JWT service waits: as MSC4195 asks,
/// unless the server takes no delay that long.
fn delegated_delay(support: DelayedEventSupport) -> Option<Duration> {
    match support {
        DelayedEventSupport::Unsupported => None,
        DelayedEventSupport::Supported { max_delay } => {
            Some(max_delay.map_or(DELEGATED_LEAVE_DELAY, |longest| {
                longest.min(DELEGATED_LEAVE_DELAY)
            }))
        }
    }
}

/// How often a lost membership is published again: as often as the leave
/// would be restarted.
fn retry_interval(support: DelayedEventSupport) -> Duration {
    leave_delay(support).unwrap_or(LEAVE_DELAY) / 2
}

impl Keeper {
    fn device(&self) -> OwnDevice<'_> {
        OwnDevice {
            user_id: &self.own_user_id,
            device_id: &self.device_id,
        }
    }

    fn set_status(&self, change: impl FnOnce(&mut OwnStatus)) {
        self.session
            .calls
            .set_status(&self.room_id, &self.control, change);
    }

    pub(crate) async fn run(
        mut self,
        mut controls: mpsc::UnboundedReceiver<Control>,
        joined: oneshot::Sender<Result<OwnedEventId, HubError>>,
    ) {
        if let Some(asked_to_leave) = self.leaves_before_publishing(&mut controls) {
            self.session.calls.keeper_done(&self.room_id, &self.control);
            let _ = joined.send(Err(left_before_joining()));
            for left in asked_to_leave {
                let _ = left.send(());
            }
            return;
        }
        let published = match self.take_over().await {
            Ok(taken_over) => self.publish_first(taken_over).await,
            Err(error) => Err(error),
        };
        let publication = match published {
            Ok(publication) => publication,
            Err(error) => {
                let code = error.code;
                self.set_status(|status| {
                    status.state = OwnCallStateData::Failed;
                    status.error = Some(code);
                });
                let _ = joined.send(Err(error));
                self.finish_failed(&mut controls);
                return;
            }
        };
        let member_id = publication.member_id.clone();
        self.set_status(|status| {
            status.state = OwnCallStateData::Joined;
            status.member_id = Some(member_id);
        });
        let _ = joined.send(Ok(publication.event_id.clone()));
        let mut standing = Standing::Out(publication);
        let mut seen = false;
        let mut media_connected = false;
        let mut ended = BTreeSet::new();
        loop {
            let (renew_at, retry_at) = match &standing {
                Standing::Out(publication) => (Some(publication.renew_at), None),
                Standing::Lost { retry_at, .. } => (None, Some(*retry_at)),
            };
            tokio::select! {
                control = controls.recv() => match control {
                    None => return,
                    Some(Control::Leave(left)) => {
                        self.leave(standing, vec![left]).await;
                        return;
                    }
                    Some(Control::Intent(intent)) => {
                        self.intent = intent;
                        self.set_status(|status| status.intent = intent);
                        if let Standing::Out(publication) = &mut standing {
                            publication.renew_at = Instant::now();
                        }
                    }
                    Some(Control::MediaConnected(done)) => {
                        media_connected = true;
                        let delegated = match &mut standing {
                            Standing::Out(publication) => self.delegate(publication).await,
                            Standing::Lost { .. } => Err(HubError::not_found("The membership is lost")),
                        };
                        let _ = done.send(delegated);
                    }
                    Some(Control::Lease(lease)) => {
                        let _ = lease.send(Some(Lease {
                            transport: self.transport.clone(),
                            member_id: standing.publication().member_id.clone(),
                        }));
                    }
                    Some(Control::Membership { may_stay: false, .. }) => {
                        self.unpublish(standing.into_publication(), LeaveReason::SlotClosed).await;
                        self.end(CallEndReasonData::SlotClosed);
                        return;
                    }
                    Some(Control::Membership { present: true, left_behind, .. }) => {
                        seen = true;
                        self.end_left_behind(left_behind, &mut ended).await;
                    }
                    Some(Control::Membership { present: false, left_behind, .. }) => {
                        self.end_left_behind(left_behind, &mut ended).await;
                        let Standing::Out(publication) = &standing else {
                            continue;
                        };
                        if !seen {
                            continue;
                        }
                        match self.why_missing(publication).await {
                            Missing::LeaveSent => {
                                seen = false;
                                match self.rejoin(standing, media_connected, &mut controls).await {
                                    Some(rejoined) => standing = rejoined,
                                    None => return,
                                }
                            }
                            Missing::EndedElsewhere => {
                                let publication = standing.into_publication();
                                self.cancel(publication.delay).await;
                                for other in publication.others {
                                    self.cancel(Some(other)).await;
                                }
                                calls_handover::keep(&self.session, &self.room_id, None).await;
                                self.end(CallEndReasonData::RemovedElsewhere);
                                return;
                            }
                            // The next change of the call asks again.
                            Missing::Unknown => {}
                        }
                    }
                    // An encrypted sticky membership is no member to a device
                    // that can't read it, and only one sent from now on
                    // reaches it: Element Call keeps the media keys of such a
                    // device's peer back for want of its membership.
                    Some(Control::NewKeyRecipients) => {
                        if let Standing::Out(publication) = &mut standing
                            && publication.mode == PublishMode::Sticky
                        {
                            publication.renew_at = Instant::now();
                        }
                    }
                    Some(Control::LeaveSent { id }) => {
                        let ours = matches!(
                            &standing,
                            Standing::Out(publication) if publication
                                .delay
                                .iter()
                                .chain(&publication.others)
                                .any(|delay| delay.id == id)
                        );
                        if ours {
                            seen = false;
                            match self.rejoin(standing, media_connected, &mut controls).await {
                                Some(rejoined) => standing = rejoined,
                                None => return,
                            }
                        }
                    }
                },
                () = until(renew_at) => {
                    if let Standing::Out(publication) = &mut standing
                        && !self.renew(publication).await
                    {
                        seen = false;
                        match self.rejoin(standing, media_connected, &mut controls).await {
                            Some(rejoined) => standing = rejoined,
                            None => return,
                        }
                    }
                }
                () = until(retry_at) => {
                    match self.rejoin(standing, media_connected, &mut controls).await {
                        Some(rejoined) => standing = rejoined,
                        None => return,
                    }
                }
            }
        }
    }

    /// The leaves asked for before the keeper started, which leave nothing
    /// to publish; other controls are answered as by a device not in the
    /// call yet.
    fn leaves_before_publishing(
        &mut self,
        controls: &mut mpsc::UnboundedReceiver<Control>,
    ) -> Option<Vec<oneshot::Sender<()>>> {
        let mut asked_to_leave = Vec::new();
        let mut kept = Vec::new();
        while let Ok(control) = controls.try_recv() {
            match control {
                Control::Leave(left) => asked_to_leave.push(left),
                Control::Intent(intent) => self.intent = intent,
                other => kept.push(other),
            }
        }
        if asked_to_leave.is_empty() {
            for control in kept {
                // Its own channel, which the keeper reads from next.
                let _ = self.control.send(control);
            }
            return None;
        }
        Some(asked_to_leave)
    }

    /// The join failed. A leave asked for meanwhile leaves no failure behind.
    fn finish_failed(&self, controls: &mut mpsc::UnboundedReceiver<Control>) {
        let mut asked_to_leave = Vec::new();
        while let Ok(control) = controls.try_recv() {
            if let Control::Leave(left) = control {
                asked_to_leave.push(left);
            }
        }
        if !asked_to_leave.is_empty() {
            self.set_status(|status| status.state = OwnCallStateData::Idle);
        }
        self.session.calls.keeper_done(&self.room_id, &self.control);
        for left in asked_to_leave {
            let _ = left.send(());
        }
    }

    /// The call is over for this device without it hanging up.
    fn end(&self, reason: CallEndReasonData) {
        self.set_status(|status| {
            status.state = OwnCallStateData::Ended;
            status.ended = Some(reason);
            status.member_id = None;
        });
        self.session.calls.keeper_done(&self.room_id, &self.control);
    }

    /// Asks the server about the delayed leaves of a membership that went
    /// missing: one gone means that it was sent.
    async fn why_missing(&self, publication: &Publication) -> Missing {
        let Some(delay) = &publication.delay else {
            return Missing::EndedElsewhere;
        };
        let mut missing = Missing::EndedElsewhere;
        for delay in std::iter::once(delay).chain(&publication.others) {
            match self
                .session
                .rtc
                .delayed
                .update(&delay.id, DelayedAction::Restart)
                .await
            {
                Ok(()) => {}
                Err(DelayedEventError::NotFound) => return Missing::LeaveSent,
                Err(error) => {
                    eprintln!(
                        "meteor: asking for the leave of the call of {} failed: {error}",
                        self.room_id
                    );
                    missing = Missing::Unknown;
                }
            }
        }
        missing
    }

    /// Ends the memberships `left_behind` that weren't ended yet, as their
    /// delayed leave would: they are the device's, which this process is the
    /// only one to use, and only stand in the way of the one it is in the
    /// call as. A leave that fails is left to the delayed one.
    async fn end_left_behind(&self, left_behind: Vec<String>, ended: &mut BTreeSet<String>) {
        for member_id in left_behind {
            if !ended.insert(member_id.clone()) {
                continue;
            }
            let leave = match message(sticky_leave(&member_id, LeaveReason::DelayedLeave)) {
                Ok(leave) => leave,
                Err(error) => {
                    eprintln!("meteor: {}", error.message);
                    continue;
                }
            };
            if let Err(error) = self
                .session
                .rtc
                .sticky
                .send(&self.room_id, RTC_MEMBER, leave, MEMBERSHIP_LIFETIME)
                .await
            {
                eprintln!(
                    "meteor: ending a membership left behind in the call of {} failed: {error}",
                    self.room_id
                );
            }
        }
    }

    /// Takes the membership back and says so to everyone who asked.
    async fn leave(&self, standing: Standing, asked: Vec<oneshot::Sender<()>>) {
        self.set_status(|status| status.state = OwnCallStateData::Leaving);
        self.unpublish(standing.into_publication(), LeaveReason::Leave)
            .await;
        self.session.calls.keeper_done(&self.room_id, &self.control);
        for left in asked {
            let _ = left.send(());
        }
    }

    /// The leaves asked for and not read yet; the other controls go back to
    /// be read next.
    fn asked_to_leave(
        &self,
        controls: &mut mpsc::UnboundedReceiver<Control>,
    ) -> Vec<oneshot::Sender<()>> {
        let mut asked = Vec::new();
        let mut kept = Vec::new();
        while let Ok(control) = controls.try_recv() {
            match control {
                Control::Leave(left) => asked.push(left),
                other => kept.push(other),
            }
        }
        for control in kept {
            // Its own channel, which the keeper reads from next.
            let _ = self.control.send(control);
        }
        asked
    }

    /// Publishes the membership again after its delayed leave was sent, as
    /// the member of `previous` where the mode allows, and hands the new
    /// leave to the JWT service again if the media was connected. A leave
    /// asked for meanwhile is done instead, and `None` says the call is
    /// over: the media leaving the SFU first sends the delayed leave the
    /// JWT service holds, and a membership published again would show the
    /// device back in the call until the leave came.
    async fn rejoin(
        &self,
        standing: Standing,
        media_connected: bool,
        controls: &mut mpsc::UnboundedReceiver<Control>,
    ) -> Option<Standing> {
        let asked = self.asked_to_leave(controls);
        if !asked.is_empty() {
            self.leave(standing, asked).await;
            return None;
        }
        let mut previous = standing.into_publication();
        // The old leaves may still be pending, and must not end the new
        // membership; if they are gone, so much the better.
        let leaves = previous
            .delay
            .take()
            .into_iter()
            .chain(std::mem::take(&mut previous.others))
            .collect();
        previous.others = self.call_off(leaves).await.pending;
        match self.publish(Some(&previous), None).await {
            Ok(mut publication) => {
                publication.others = std::mem::take(&mut previous.others);
                self.keep_publication(&publication).await;
                let member_id = publication.member_id.clone();
                self.set_status(|status| {
                    status.state = OwnCallStateData::Joined;
                    status.member_id = Some(member_id);
                    status.error = None;
                });
                if media_connected && let Err(error) = self.delegate(&mut publication).await {
                    eprintln!(
                        "meteor: handing over the leave of the call of {} failed: {}",
                        self.room_id, error.message
                    );
                }
                Some(Standing::Out(publication))
            }
            Err(error) => {
                eprintln!(
                    "meteor: joining the call of {} again failed: {}",
                    self.room_id, error.message
                );
                self.set_status(|status| {
                    status.state = OwnCallStateData::Joining;
                    status.error = Some(error.code);
                });
                Some(Standing::Lost {
                    previous,
                    retry_at: later(retry_interval(self.offer.delayed)),
                })
            }
        }
    }

    /// Publishes the membership for the first time, as the member taken over
    /// where there is one. Its leaves are called off only once it is out
    /// again, as until then they end it as they would have; one gone by then
    /// may have ended it after it went out, so it goes out once more.
    async fn publish_first(&self, taken_over: Option<TakenOver>) -> Result<Publication, HubError> {
        let Some(TakenOver { member_id, leaves }) = taken_over else {
            return self.publish(None, None).await;
        };
        let mut publication = self.publish(None, Some((&member_id, &leaves))).await?;
        if publication.member_id != member_id {
            return Ok(publication);
        }
        let called_off = self.call_off(leaves).await;
        publication.others = called_off.pending;
        if called_off.gone {
            publication.renew_at = Instant::now();
        }
        self.keep_publication(&publication).await;
        Ok(publication)
    }

    /// Publishes the membership as the member of `previous`, or of
    /// `taken_over` with its pending leaves, where the mode allows.
    async fn publish(
        &self,
        previous: Option<&Publication>,
        taken_over: Option<(&str, &[Delay])>,
    ) -> Result<Publication, HubError> {
        let mode = PublishMode::choose(self.offer.sticky, self.session.calls.sticky_refused());
        if mode == PublishMode::Sticky {
            let (member_id, others) = match (previous, taken_over) {
                (Some(previous), _) if previous.mode == PublishMode::Sticky => {
                    (previous.member_id.clone(), delay_ids(&previous.others))
                }
                (None, Some((member_id, leaves))) => (member_id.to_owned(), delay_ids(leaves)),
                _ => (TransactionId::new().to_string(), Vec::new()),
            };
            match self.publish_sticky(member_id, others).await {
                Ok(publication) => return Ok(publication),
                Err(StickyOutcome::Refused) => self.session.calls.refuse_sticky(),
                Err(StickyOutcome::Failed(error)) => return Err(error),
            }
        }
        self.publish_state(previous).await
    }

    /// Schedules the leave of the membership `member_id` with `delay`. A
    /// server whose delayed event paths turn out to answer nothing has calls
    /// without them.
    async fn schedule_leave(
        &self,
        mode: PublishMode,
        member_id: &str,
        delay: Duration,
    ) -> Result<Option<String>, HubError> {
        let delayed = &self.session.rtc.delayed;
        let scheduled = match mode {
            PublishMode::Sticky => {
                delayed
                    .schedule(DelayedEvent {
                        room_id: self.room_id.clone(),
                        event_type: RTC_MEMBER.to_owned(),
                        content: message(sticky_leave(member_id, LeaveReason::DelayedLeave))?,
                        delay,
                        sticky_duration: Some(MEMBERSHIP_LIFETIME),
                    })
                    .await
            }
            PublishMode::State => {
                delayed
                    .schedule_state(DelayedStateEvent {
                        room_id: self.room_id.clone(),
                        event_type: CALL_MEMBER.to_owned(),
                        state_key: self.device().state_key(),
                        content: state(state_leave())?,
                        delay,
                    })
                    .await
            }
        };
        match scheduled {
            Ok(id) => Ok(Some(id)),
            Err(DelayedEventError::Unsupported) => Ok(None),
            Err(error) => Err(delayed_failure(error)),
        }
    }

    /// The delayed leave of a new membership, restarted from now on.
    async fn kept_leave(
        &self,
        mode: PublishMode,
        member_id: &str,
    ) -> Result<Option<Delay>, HubError> {
        let Some(delay) = leave_delay(self.offer.delayed) else {
            return Ok(None);
        };
        let scheduled = self.schedule_leave(mode, member_id, delay).await?;
        Ok(scheduled.map(|id| Delay {
            restarter: Some(Restarter::start(self, id.clone(), delay)),
            id,
        }))
    }

    /// The member a process of this device before this one left behind in
    /// the call, if it kept its delayed leaves. A leave the server can't be
    /// asked to wait fails the join: joining as another member beside it
    /// would get the media keys of the device to it (see `calls_handover`).
    /// The next join asks again.
    async fn take_over(&self) -> Result<Option<TakenOver>, HubError> {
        let Some(handover) = calls_handover::left_behind(&self.session, &self.room_id).await else {
            return Ok(None);
        };
        if !self.left_behind.contains(&handover.member_id) {
            calls_handover::keep(&self.session, &self.room_id, None).await;
            return Ok(None);
        }
        let mut leaves = Vec::new();
        for id in handover.delay_ids {
            match self
                .session
                .rtc
                .delayed
                .update(&id, DelayedAction::Restart)
                .await
            {
                Ok(()) => leaves.push(self.restarted(id)),
                // Sent already, so before the membership goes out again.
                Err(DelayedEventError::NotFound) => {}
                Err(error) => return Err(delayed_failure(error)),
            }
        }
        Ok(Some(TakenOver {
            member_id: handover.member_id,
            leaves,
        }))
    }

    /// The delayed leave `id`, just restarted, restarted from now on.
    fn restarted(&self, id: String) -> Delay {
        Delay {
            restarter: leave_delay(self.offer.delayed)
                .map(|delay| Restarter::start(self, id.clone(), delay)),
            id,
        }
    }

    /// Calls off the delayed leaves `delays`. One the server couldn't be
    /// asked about may still end the membership, so it stays pending and is
    /// restarted on.
    async fn call_off(&self, delays: Vec<Delay>) -> CalledOff {
        let mut called_off = CalledOff {
            pending: Vec::new(),
            gone: false,
        };
        for Delay { id, restarter } in delays {
            match self
                .session
                .rtc
                .delayed
                .update(&id, DelayedAction::Cancel)
                .await
            {
                Ok(()) => {}
                Err(DelayedEventError::NotFound) => called_off.gone = true,
                Err(error) => {
                    eprintln!("meteor: cancelling the leave of a call failed: {error}");
                    called_off.pending.push(match restarter {
                        Some(restarter) => Delay {
                            id,
                            restarter: Some(restarter),
                        },
                        None => self.restarted(id),
                    });
                }
            }
        }
        called_off
    }

    /// Keeps the membership `member_id` with `delay` for the next process,
    /// along with its `others` leaves that may still be pending.
    async fn keep_handover(&self, member_id: &str, delay: Option<&Delay>, others: &[String]) {
        let mut delay_ids: Vec<String> = delay.map(|delay| delay.id.clone()).into_iter().collect();
        delay_ids.extend_from_slice(others);
        let handover = (!delay_ids.is_empty()).then(|| Handover {
            member_id: member_id.to_owned(),
            delay_ids,
        });
        calls_handover::keep(&self.session, &self.room_id, handover).await;
    }

    async fn publish_sticky(
        &self,
        member_id: String,
        others: Vec<String>,
    ) -> Result<Publication, StickyOutcome> {
        let delay = self
            .kept_leave(PublishMode::Sticky, &member_id)
            .await
            .map_err(StickyOutcome::Failed)?;
        self.keep_handover(&member_id, delay.as_ref(), &others)
            .await;
        let join = message(sticky_join(
            self.device(),
            &member_id,
            self.intent,
            &self.transport.json,
        ))?;
        let sent = self
            .session
            .rtc
            .sticky
            .send(&self.room_id, RTC_MEMBER, join, MEMBERSHIP_LIFETIME)
            .await;
        match sent {
            Ok(event_id) => Ok(Publication {
                mode: PublishMode::Sticky,
                event_id,
                member_id,
                delay,
                others: Vec::new(),
                created: now(),
                renew_at: later(MEMBERSHIP_LIFETIME / 2),
            }),
            Err(error) => {
                self.cancel(delay).await;
                self.keep_handover(&member_id, None, &others).await;
                match error {
                    StickyError::NotHonoured(_) => Err(StickyOutcome::Refused),
                    other => Err(StickyOutcome::Failed(sticky_failure(other))),
                }
            }
        }
    }

    async fn publish_state(&self, previous: Option<&Publication>) -> Result<Publication, HubError> {
        let member_id = self.device().state_member_id();
        calls_handover::keep(&self.session, &self.room_id, None).await;
        let delay = self.kept_leave(PublishMode::State, &member_id).await?;
        let created = previous
            .filter(|previous| previous.mode == PublishMode::State)
            .map_or_else(now, |previous| previous.created);
        match self.send_state_membership(created).await {
            Ok(event_id) => Ok(Publication {
                mode: PublishMode::State,
                event_id,
                member_id,
                delay,
                others: Vec::new(),
                created,
                renew_at: later(MEMBERSHIP_LIFETIME / 2),
            }),
            Err(error) => {
                self.cancel(delay).await;
                Err(error)
            }
        }
    }

    async fn send_state_membership(
        &self,
        created: MilliSecondsSinceUnixEpoch,
    ) -> Result<OwnedEventId, HubError> {
        let lasts_until = u64::from(now().0)
            .saturating_add(u64::try_from(MEMBERSHIP_LIFETIME.as_millis()).unwrap_or(u64::MAX));
        let content = state_join(
            self.device(),
            self.intent,
            &self.transport.json,
            created,
            MilliSecondsSinceUnixEpoch(UInt::new_saturating(lasts_until)),
        );
        send_state(
            &self.session,
            &self.room_id,
            StateEventType::from(CALL_MEMBER),
            &self.device().state_key(),
            content,
        )
        .await
        .map_err(|error| error.to_hub("Failed to join the call"))
    }

    /// Stops restarting the delayed leave and cancels it.
    async fn cancel(&self, delay: Option<Delay>) {
        let Some(Delay { id, restarter }) = delay else {
            return;
        };
        drop(restarter);
        match self
            .session
            .rtc
            .delayed
            .update(&id, DelayedAction::Cancel)
            .await
        {
            // The leave was sent or cancelled already, by the server or the
            // SFU it was handed to: either way it will not run.
            Ok(()) | Err(DelayedEventError::NotFound) => {}
            Err(error) => eprintln!("meteor: cancelling the leave of a call failed: {error}"),
        }
    }

    /// Sends the membership again before it runs out; `false` means that the
    /// server doesn't take it as one any more.
    async fn renew(&self, publication: &mut Publication) -> bool {
        publication.renew_at = later(MEMBERSHIP_LIFETIME / 2);
        let renewed = match publication.mode {
            PublishMode::Sticky => {
                let join = match message(sticky_join(
                    self.device(),
                    &publication.member_id,
                    self.intent,
                    &self.transport.json,
                )) {
                    Ok(join) => join,
                    Err(error) => {
                        eprintln!(
                            "meteor: renewing a call membership failed: {}",
                            error.message
                        );
                        return true;
                    }
                };
                match self
                    .session
                    .rtc
                    .sticky
                    .send(&self.room_id, RTC_MEMBER, join, MEMBERSHIP_LIFETIME)
                    .await
                {
                    Ok(_) => Ok(()),
                    Err(StickyError::NotHonoured(_)) => {
                        self.session.calls.refuse_sticky();
                        return false;
                    }
                    Err(error) => Err(sticky_failure(error)),
                }
            }
            PublishMode::State => self
                .send_state_membership(publication.created)
                .await
                .map(|_| ()),
        };
        if let Err(error) = renewed {
            eprintln!(
                "meteor: renewing the membership of the call of {} failed: {}",
                self.room_id, error.message
            );
            publication.renew_at = later(retry_interval(self.offer.delayed));
        }
        true
    }

    /// Hands a leave of the delay MSC4195 asks for to the SFU's JWT service,
    /// where it has one, and lets the short one go once the service took it.
    /// Until then, and where it doesn't, the device keeps restarting the
    /// short one.
    async fn delegate(&self, publication: &mut Publication) -> Result<(), HubError> {
        let Some(current) = &publication.delay else {
            return Ok(());
        };
        if current.restarter.is_none() {
            return Ok(());
        }
        let Some(delay) = delegated_delay(self.offer.delayed) else {
            return Ok(());
        };
        let Some(id) = self
            .schedule_leave(publication.mode, &publication.member_id, delay)
            .await?
        else {
            return Ok(());
        };
        let handed = Delay {
            id,
            restarter: None,
        };
        if publication.mode == PublishMode::Sticky {
            let mut others = delay_ids(&publication.others);
            others.push(handed.id.clone());
            self.keep_handover(&publication.member_id, Some(current), &others)
                .await;
        }
        let delegated = self
            .session
            .rtc
            .livekit
            .delegate_delayed_leave(DelayedLeave {
                transport: &self.transport,
                room_id: &self.room_id,
                slot_id: CALL_SLOT_ID,
                member_id: &publication.member_id,
                delay_id: &handed.id,
                delay,
            })
            .await;
        match delegated {
            Ok(()) => {
                let short = publication.delay.replace(handed);
                self.call_off_others(publication, short.into_iter().collect())
                    .await;
                Ok(())
            }
            Err(LiveKitError::Unsupported) => {
                self.call_off_others(publication, vec![handed]).await;
                Ok(())
            }
            Err(error) => {
                self.call_off_others(publication, vec![handed]).await;
                Err(livekit_failure(error))
            }
        }
    }

    /// Calls off the leaves `delays` besides those of `publication`, which
    /// keeps those that may still be pending.
    async fn call_off_others(&self, publication: &mut Publication, delays: Vec<Delay>) {
        let pending = self.call_off(delays).await.pending;
        publication.others.extend(pending);
        self.keep_publication(publication).await;
    }

    /// Keeps what the next process needs to take `publication` over.
    async fn keep_publication(&self, publication: &Publication) {
        match publication.mode {
            PublishMode::Sticky => {
                let others = delay_ids(&publication.others);
                self.keep_handover(&publication.member_id, publication.delay.as_ref(), &others)
                    .await;
            }
            PublishMode::State => calls_handover::keep(&self.session, &self.room_id, None).await,
        }
    }

    /// Ends the membership: the leave goes out now, and the delayed one is
    /// either it or cancelled.
    /// What the next process needs to take the membership over is kept until
    /// it is known to have left.
    async fn unpublish(&self, publication: Publication, reason: LeaveReason) {
        let left = match publication.mode {
            PublishMode::Sticky => {
                let sent = match message(sticky_leave(&publication.member_id, reason)) {
                    Ok(leave) => self
                        .session
                        .rtc
                        .sticky
                        .send(&self.room_id, RTC_MEMBER, leave, MEMBERSHIP_LIFETIME)
                        .await
                        .map(|_| ())
                        .or_else(|error| match error {
                            StickyError::NotHonoured(_) => Ok(()),
                            other => Err(sticky_failure(other)),
                        }),
                    Err(error) => Err(error),
                };
                match sent {
                    Ok(()) => {
                        self.cancel(publication.delay).await;
                        for other in publication.others {
                            self.cancel(Some(other)).await;
                        }
                        Ok(())
                    }
                    Err(error) => self.send_delayed_leave(publication.delay, error).await,
                }
            }
            PublishMode::State => match publication.delay {
                Some(Delay { id, restarter }) => {
                    drop(restarter);
                    match self
                        .session
                        .rtc
                        .delayed
                        .update(&id, DelayedAction::Send)
                        .await
                    {
                        Ok(()) => Ok(()),
                        Err(_) => self.send_state_leave().await,
                    }
                }
                None => self.send_state_leave().await,
            },
        };
        match left {
            Ok(()) => calls_handover::keep(&self.session, &self.room_id, None).await,
            Err(error) => eprintln!(
                "meteor: leaving the call of {} failed: {}",
                self.room_id, error.message
            ),
        }
    }

    async fn send_delayed_leave(
        &self,
        delay: Option<Delay>,
        error: HubError,
    ) -> Result<(), HubError> {
        let Some(Delay { id, restarter }) = delay else {
            return Err(error);
        };
        drop(restarter);
        self.session
            .rtc
            .delayed
            .update(&id, DelayedAction::Send)
            .await
            .map_err(delayed_failure)
    }

    async fn send_state_leave(&self) -> Result<(), HubError> {
        send_state(
            &self.session,
            &self.room_id,
            StateEventType::from(CALL_MEMBER),
            &self.device().state_key(),
            state_leave(),
        )
        .await
        .map(|_| ())
        .map_err(|error| error.to_hub("Failed to leave the call"))
    }
}

/// What a join that a leave came before answers.
pub(crate) fn left_before_joining() -> HubError {
    HubError::new(ErrorCode::Cancelled, "The call was left before joining it")
}

enum StickyOutcome {
    /// The server sent the membership without making it sticky.
    Refused,
    Failed(HubError),
}

impl From<HubError> for StickyOutcome {
    fn from(error: HubError) -> Self {
        Self::Failed(error)
    }
}

/// Returns at `at`, or never without it.
async fn until(at: Option<Instant>) {
    match at {
        Some(at) => sleep_until(at).await,
        None => std::future::pending().await,
    }
}

#[cfg(test)]
#[path = "calls_keeper_tests.rs"]
mod tests;
