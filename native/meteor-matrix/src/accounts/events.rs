//! What an account and the app tell their user interface. Event names and
//! payload shapes are mirrored by `HubEvents` in
//! `lib/services/native/hub.dart`, and listed in `native/headless/PROTOCOL.md`.
//!
//! An event knows its wire name and JSON itself, so that every [`EventSink`]
//! sends the same thing.

use crate::error::OpResult;
use crate::rooms::RoomListSnapshot;
use futures_util::future::BoxFuture;
use meteor_dto::{
    AccountId, AccountUnreadData, CallLogChangedData, CallMediaKeyData, CallSessionData, ErrorCode,
    IncomingCallData, KnockRequestsData, MediaPreviewConfigData, NotificationDefaultsData,
    NotificationNewsData, OwnMembershipData, PinnedMessagesData, QrLoginProgress,
    RoomIdentityWarningsData, RoomKeyDownloadData, RoomListChangedData, SearchIndexCoverageData,
    SpaceRoomData, SpaceRoomListData, SyncStatusData, TransferData, TypingUsersData,
    UserIdentitiesChangedData, UserPresenceData, VerificationStatusResponse,
};
use serde::Serialize;

/// Where events leave the account runtime.
pub trait EventSink: Send + Sync {
    fn emit(&self, account: &AccountId, event: AccountEvent);
    fn emit_app(&self, event: AppEvent);

    /// Resolves once the sink can take more. A background loop awaits this
    /// between rounds, holding no lock, so that a reader that fell behind
    /// slows the loop down instead of growing a queue.
    fn room_for_events(&self) -> BoxFuture<'static, ()> {
        Box::pin(std::future::ready(()))
    }
}

/// The room list has a new revision. Only the revision goes out as JSON: the
/// app reads the rows through `meteor_room_list_snapshot`, and a listener in
/// the same process takes them from here.
#[derive(Clone, Debug)]
pub struct RoomListNews {
    pub data: RoomListChangedData,
    pub snapshot: RoomListSnapshot,
}

/// What goes out as an event's JSON.
trait Payload {
    fn to_json(&self) -> serde_json::Result<String>;
}

impl<T: Serialize> Payload for T {
    fn to_json(&self) -> serde_json::Result<String> {
        serde_json::to_string(self)
    }
}

impl Payload for RoomListNews {
    fn to_json(&self) -> serde_json::Result<String> {
        serde_json::to_string(&self.data)
    }
}

macro_rules! events {
    ($(#[$meta:meta])* $name:ident { $($(#[$variant_meta:meta])* $variant:ident($payload:ty) = $wire:literal,)* }) => {
        $(#[$meta])*
        pub enum $name {
            $($(#[$variant_meta])* $variant($payload),)*
        }

        impl $name {
            pub const NAMES: &[&str] = &[$($wire),*];
            /// Each variant's name in Rust, with the name of its event.
            pub const VARIANTS: &[(&str, &str)] = &[$((stringify!($variant), $wire)),*];

            pub fn name(&self) -> &'static str {
                match self {
                    $(Self::$variant(_) => $wire,)*
                }
            }

            /// The JSON of the payload.
            pub fn to_json(&self) -> serde_json::Result<String> {
                match self {
                    $(Self::$variant(payload) => Payload::to_json(payload),)*
                }
            }
        }
    };
}

events! {
    /// An event of one account.
    AccountEvent {
        SyncState(SyncStatusData) = "sync_state",
        SearchIndexCoverage(SearchIndexCoverage) = "search_index_coverage",
        /// The room list has a new revision; see `meteor_room_list_snapshot`.
        RoomListChanged(RoomListNews) = "room_list_changed",
        /// Sync changed the state of the room with this ID; its details are
        /// worth reloading.
        RoomDetailsChanged(String) = "room_details_changed",
        /// The image packs offered in the room with this ID, or in every room
        /// for `None`, may have changed.
        ImagePacksChanged(Option<String>) = "image_packs_changed",
        /// The joined top-level spaces, re-sent with every room list refresh.
        SpaceList(Vec<SpaceRoomData>) = "space_list",
        /// Full snapshot of a space room list opened with
        /// `open_space_room_list`.
        SpaceRoomList(SpaceRoomListData) = "space_room_list",
        /// A batch of users whose presence changed, coalesced so a sync
        /// carrying many presence updates reaches Dart as one event.
        PresenceChanged(Vec<UserPresenceData>) = "presence_changed",
        IgnoredUsers(Vec<String>) = "ignored_users",
        /// The account's notification defaults, after a change of its push
        /// rules from here or elsewhere.
        NotificationDefaults(NotificationDefaultsData) = "notification_defaults",
        /// The account's recently used emoji, most used first.
        RecentEmoji(Vec<String>) = "recent_emoji",
        /// The account's MSC4278 settings changed, here or elsewhere.
        MediaPreviewConfig(MediaPreviewConfigData) = "media_preview_config",
        VerificationStatus(VerificationStatusResponse) = "verification_status",
        TimelineChanged(TimelineChanged) = "timeline_changed",
        TimelineHistoryGap(TimelineHistoryGap) = "timeline_history_gap",
        /// Who is typing in a room whose live timeline is open; an empty list
        /// clears the indicator.
        TypingUsers(TypingUsersData) = "typing_users",
        /// The members of an open room whose identity changed; an empty list
        /// clears the warning.
        RoomIdentityWarnings(RoomIdentityWarningsData) = "room_identity_warnings",
        /// Users whose identity or the user's trust in it changed, so that any
        /// status shown for them is stale.
        UserIdentitiesChanged(UserIdentitiesChangedData) = "user_identities_changed",
        /// The pending requests to join a room whose live timeline is open;
        /// empty once the room stops accepting knocks or the user may no longer
        /// answer.
        KnockRequests(KnockRequestsData) = "knock_requests",
        /// The call of a room someone asked about reads differently: its
        /// participants, its slot, or this device's part in it.
        CallSession(CallSessionData) = "call_session",
        /// The calls ringing for the account across its rooms, all of them,
        /// each time that changes.
        IncomingCalls(Vec<IncomingCallData>) = "incoming_calls",
        /// The call log reads differently, or a call may have started or
        /// ended somewhere.
        CallLogChanged(CallLogChangedData) = "call_log_changed",
        /// A key to decrypt a call participant's media with, or this
        /// device's own key to encrypt with from now on.
        CallMediaKey(CallMediaKeyData) = "call_media_key",
        /// The user's own membership of a room they are not joined to changed,
        /// e.g. a knock was accepted with an invite, declined, or withdrawn.
        OwnMembershipChanged(OwnMembershipData) = "own_membership_changed",
        PinnedMessages(PinnedMessagesData) = "pinned_messages",
        /// Result of downloading the keys of a room's undecryptable messages
        /// from key backup.
        RoomKeyDownload(RoomKeyDownloadData) = "room_key_download",
        /// An attachment upload or download changed. Progress alone is
        /// throttled to about ten events a second per transfer; phase changes
        /// are sent at once.
        TransferUpdated(TransferData) = "transfer_updated",
        /// The transfer with this ID is gone: dismissed, replaced by a new
        /// upload of the same file, or dropped with its account.
        TransferRemoved(String) = "transfer_removed",
        /// The account's total changed, also while it is not in front.
        AccountUnread(AccountUnreadData) = "account_unread",
        /// An event sync brought is to be told of, with all that shows of it,
        /// or one told of before is to read differently or be taken back.
        Notification(Box<NotificationNewsData>) = "notification",
    }
}

events! {
    /// An event of the app as a whole, such as the foreground account coming
    /// or going, or the media cache that every account shares.
    AppEvent {
        /// The account now in front, if any. Sent before anything else about
        /// the change, and before the first command that needs it, so that
        /// Dart can tell in the order of the events which of them to show.
        ForegroundAccount(Option<AccountId>) = "foreground_account",
        SessionRestored(bool) = "session_restored",
        /// Sent for every login attempt that reached the network. A successful
        /// one is the navigation trigger for Dart.
        LoginCompleted(LoginCompleted) = "login_completed",
        /// This browser login attempt came back and is being exchanged for a
        /// session, so it ends with `login_completed` and can't be cancelled
        /// any more.
        BrowserLoginFinishing(u64) = "browser_login_finishing",
        /// How far signing in a device with a QR code got, on the new device
        /// and on the one that lets it in alike.
        QrLoginProgress(QrLoginProgress) = "qr_login_progress",
        LoggedOut(()) = "logged_out",
        /// The foreground account changes, announced next by
        /// `session_restored` or `login_completed`. Everything Dart holds of
        /// the account that was in front must go now.
        AccountSwitching(AccountSwitching) = "account_switching",
        /// An account other than the one in front started, ended or lost its
        /// session, so what `list_accounts` said no longer holds.
        AccountsChanged(()) = "accounts_changed",
        MediaFileProgress(MediaFileProgress) = "media_file_progress",
    }
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SearchIndexCoverage {
    pub room_id: String,
    #[serde(flatten)]
    pub coverage: SearchIndexCoverageData,
}

/// `timeline_key` is the room ID for a room's main timeline, or the key of a
/// thread timeline.
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TimelineChanged {
    pub timeline_key: String,
    pub revision: u64,
}

/// Loading back the history a rebuilt timeline carries failed (`filled` is
/// false), leaving a gap below it, or it is loaded now.
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TimelineHistoryGap {
    pub timeline_key: String,
    pub filled: bool,
    pub reached_start: bool,
}

/// The fields are private so that only [`LoginCompleted::new`] fills them,
/// which keeps `success` and the error from contradicting each other.
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct LoginCompleted {
    /// The browser login this finishes; `None` for a password login.
    attempt: Option<u64>,
    success: bool,
    error: Option<String>,
    error_code: Option<ErrorCode>,
}

impl LoginCompleted {
    pub fn new(result: OpResult<()>, attempt: Option<u64>) -> Self {
        let (error, error_code) = match result {
            Ok(()) => (None, None),
            Err(error) => (Some(error.message), Some(error.code)),
        };
        Self {
            attempt,
            success: error_code.is_none(),
            error,
            error_code,
        }
    }
}

/// `signed_out` tells a sign-out that left other accounts from a switch.
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AccountSwitching {
    pub signed_out: bool,
}

/// How far fetching a message's video or audio for playback got. Keyed by
/// the media source as Dart sent it.
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct MediaFileProgress {
    pub source: String,
    pub transferred: u64,
    pub total: Option<u64>,
}

#[cfg(test)]
mod tests {
    use super::{
        AccountEvent, AccountSwitching, AppEvent, LoginCompleted, MediaFileProgress, RoomListNews,
        RoomListSnapshot, TimelineChanged, TimelineHistoryGap,
    };
    use crate::error::OpError;
    use meteor_dto::{AccountId, ErrorCode, RoomListChangedData};
    use serde_json::{Value, json};

    const PROTOCOL: &str = include_str!("../../../headless/PROTOCOL.md");

    fn payload(json: serde_json::Result<String>) -> Option<Value> {
        serde_json::from_str(&json.ok()?).ok()
    }

    #[test]
    fn every_event_is_in_the_protocol_and_every_protocol_event_exists() {
        let names = AccountEvent::NAMES.iter().chain(AppEvent::NAMES);
        for name in names {
            assert!(PROTOCOL.contains(&format!("`{name}`")), "{name}");
        }
        assert_eq!(AccountEvent::NAMES.len(), 30);
        assert_eq!(AppEvent::NAMES.len(), 9);
    }

    /// The rows stay behind: the app reads them from the snapshot.
    #[test]
    fn a_room_list_change_goes_out_as_its_revision_alone() {
        let changed = AccountEvent::RoomListChanged(RoomListNews {
            data: RoomListChangedData {
                revision: 7,
                whole_list: true,
            },
            snapshot: RoomListSnapshot::default(),
        });
        assert_eq!(
            payload(changed.to_json()),
            Some(json!({"revision": 7, "wholeList": true}))
        );
    }

    #[test]
    fn timeline_events_keep_their_wire_form() {
        let changed = AccountEvent::TimelineChanged(TimelineChanged {
            timeline_key: "!r:x".to_owned(),
            revision: 12,
        });
        assert_eq!(changed.name(), "timeline_changed");
        assert_eq!(
            payload(changed.to_json()),
            Some(json!({"timelineKey": "!r:x", "revision": 12}))
        );

        let gap = AccountEvent::TimelineHistoryGap(TimelineHistoryGap {
            timeline_key: "!r:x".to_owned(),
            filled: true,
            reached_start: false,
        });
        assert_eq!(
            payload(gap.to_json()),
            Some(json!({"timelineKey": "!r:x", "filled": true, "reachedStart": false}))
        );
    }

    #[test]
    fn plain_payloads_are_sent_as_they_are() {
        let all_rooms = AccountEvent::ImagePacksChanged(None);
        assert_eq!(payload(all_rooms.to_json()), Some(Value::Null));
        let room = AccountEvent::RoomDetailsChanged("!r:x".to_owned());
        assert_eq!(payload(room.to_json()), Some(json!("!r:x")));
        assert_eq!(
            payload(AppEvent::SessionRestored(true).to_json()),
            Some(json!(true))
        );
        assert_eq!(
            payload(AppEvent::LoggedOut(()).to_json()),
            Some(Value::Null)
        );
    }

    #[test]
    fn a_failed_login_tells_why_in_words_and_as_a_code() {
        let result = Err(OpError::new(ErrorCode::IncorrectPassword, "No"));
        let event = AppEvent::LoginCompleted(LoginCompleted::new(result, Some(4)));
        assert_eq!(
            payload(event.to_json()),
            Some(json!({
                "attempt": 4,
                "success": false,
                "error": "No",
                "errorCode": "incorrectPassword",
            }))
        );
    }

    #[test]
    fn a_login_that_went_through_carries_no_error() {
        let event = AppEvent::LoginCompleted(LoginCompleted::new(Ok(()), None));
        assert_eq!(
            payload(event.to_json()),
            Some(json!({
                "attempt": null,
                "success": true,
                "error": null,
                "errorCode": null,
            }))
        );
    }

    #[test]
    fn app_events_keep_their_wire_form() {
        let switching = AppEvent::AccountSwitching(AccountSwitching { signed_out: true });
        assert_eq!(
            payload(switching.to_json()),
            Some(json!({"signedOut": true}))
        );
        let in_front = AppEvent::ForegroundAccount(Some(AccountId::new("k3j9")));
        assert_eq!(payload(in_front.to_json()), Some(json!("k3j9")));
        let none_in_front = AppEvent::ForegroundAccount(None);
        assert_eq!(payload(none_in_front.to_json()), Some(Value::Null));
        let progress = AppEvent::MediaFileProgress(MediaFileProgress {
            source: "mxc://x/y".to_owned(),
            transferred: 1,
            total: None,
        });
        assert_eq!(
            payload(progress.to_json()),
            Some(json!({"source": "mxc://x/y", "transferred": 1, "total": null}))
        );
    }
}
