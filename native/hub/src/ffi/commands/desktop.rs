//! The commands of the desktop integration of Linux: the notifications of
//! rooms and ringing calls and UnifiedPush, all of which Rust speaks D-Bus
//! for (`crate::ffi::desktop`). Every other system answers them as
//! unsupported, as nothing there asks for them.

use meteor_matrix::ops::{IssueOrder, Turn};
use std::sync::LazyLock;

/// What changes what the desktop shows takes effect in the order it was
/// issued: Dart's commands marked `#[in_desktop_order]` in the table, and
/// what Rust tells of (`ffi::desktop`).
static ISSUED: LazyLock<IssueOrder> = LazyLock::new(IssueOrder::default);

/// A place after everything issued of the desktop so far.
pub(in crate::ffi) fn issue_turn() -> Turn {
    ISSUED.take_turn()
}

#[cfg(not(target_os = "linux"))]
pub(super) use elsewhere::*;
#[cfg(target_os = "linux")]
pub(super) use linux::*;

/// Every command answers that it is for the Linux desktop.
#[cfg(not(target_os = "linux"))]
mod elsewhere {
    use super::super::Call;
    use meteor_dto::{
        ChangeDesktopMessageArgs, DataDirArgs, DesktopCallArgs, DesktopOwnLineArgs,
        DesktopPresenceArgs, DesktopShownData, ErrorCode, HubError, HubResult, RoomArgs,
        ShowDesktopCallArgs, ShowDesktopMessageArgs, UnifiedPushDistributorsData,
        UnifiedPushReachData, UnifiedPushRegisterArgs, UnifiedPushRegistrationData,
        WithdrawDesktopMessageArgs,
    };

    fn unsupported<T>(call: &Call<'_>) -> HubResult<T> {
        Err(HubError::new(
            ErrorCode::Unsupported,
            format!("{} is for the Linux desktop", call.name),
        ))
    }

    macro_rules! elsewhere {
        ($($name:ident($args:ty) -> $answer:ty;)*) => {$(
            pub(in crate::ffi::commands) async fn $name(call: Call<'_>, _: $args) -> HubResult<$answer> {
                unsupported(&call)
            }
        )*};
    }

    elsewhere! {
        desktop_notifications_start(DataDirArgs) -> ();
        desktop_set_presence(DesktopPresenceArgs) -> ();
        desktop_show_message(ShowDesktopMessageArgs) -> DesktopShownData;
        desktop_replace_message(ChangeDesktopMessageArgs) -> ();
        desktop_withdraw_message(WithdrawDesktopMessageArgs) -> ();
        desktop_add_own_line(DesktopOwnLineArgs) -> ();
        desktop_close_room(RoomArgs) -> ();
        desktop_show_call(ShowDesktopCallArgs) -> bool;
        desktop_close_call(DesktopCallArgs) -> ();
        unified_push_distributors(DataDirArgs) -> UnifiedPushDistributorsData;
        unified_push_registration(DataDirArgs) -> UnifiedPushRegistrationData;
        unified_push_register(UnifiedPushRegisterArgs) -> UnifiedPushReachData;
        unified_push_unregister(DataDirArgs) -> UnifiedPushReachData;
    }

    pub(in crate::ffi::commands) async fn desktop_close_all(call: Call<'_>) -> HubResult<()> {
        unsupported(&call)
    }

    pub(in crate::ffi::commands) async fn unified_push_close(call: Call<'_>) -> HubResult<()> {
        unsupported(&call)
    }
}

#[cfg(target_os = "linux")]
mod linux {
    use super::super::Call;
    use crate::ffi::desktop::{self, Ask, Issued, Line, Message, OfAccount, OwnLine};
    use meteor_dbus::{CallLabels, NotifiedCall, server::RoomLabels};
    use meteor_dto::{
        ChangeDesktopMessageArgs, DataDirArgs, DesktopCallArgs, DesktopCallLabelsData,
        DesktopLineData, DesktopMessageData, DesktopOwnLineArgs, DesktopPresenceArgs,
        DesktopRoomLabelsData, DesktopShownData, HubResult, RoomArgs, ShowDesktopCallArgs,
        ShowDesktopMessageArgs, UnifiedPushDistributorsData, UnifiedPushReachData,
        UnifiedPushRegisterArgs, UnifiedPushRegistrationData, WithdrawDesktopMessageArgs,
    };

    fn room_labels(labels: DesktopRoomLabelsData) -> RoomLabels {
        RoomLabels {
            open: labels.open,
            mark_read: labels.mark_read,
            reply: labels.reply,
            reply_placeholder: labels.reply_placeholder,
        }
    }

    fn call_labels(labels: DesktopCallLabelsData) -> CallLabels {
        CallLabels {
            open: labels.open,
            answer: labels.answer,
            decline: labels.decline,
        }
    }

    fn line(line: DesktopLineData) -> Line {
        Line {
            sender_id: line.sender_id,
            body: line.body,
            timestamp_millis: line.timestamp_millis,
            event_id: line.event_id,
        }
    }

    fn message(message: DesktopMessageData) -> Message {
        Message {
            account_id: message.account_id,
            room_id: message.room_id,
            room_name: message.room_name,
            event_id: message.event_id,
            avatar_url: message.avatar_url,
            avatar_path: message.avatar_path,
            sender_avatar_path: message.sender_avatar_path,
            is_unreadable: message.is_unreadable,
            line: line(message.line),
        }
    }

    /// The command's place among what changes the desktop, taken as it was
    /// issued.
    fn issued(call: &mut Call<'_>) -> Issued {
        Issued::at(call.issue_turn.take())
    }

    pub(in crate::ffi::commands) async fn desktop_notifications_start(
        _call: Call<'_>,
        a: DataDirArgs,
    ) -> HubResult<()> {
        desktop::start(&a.data_dir);
        Ok(())
    }

    pub(in crate::ffi::commands) async fn desktop_set_presence(
        mut call: Call<'_>,
        a: DesktopPresenceArgs,
    ) -> HubResult<()> {
        let presence = desktop::Presence {
            shows: a.shows,
            in_front: a.in_front,
            open_room_id: a.open_room_id,
            notifies_in_front: a.notifies_in_front,
            alerted_calls: a.alerted_calls,
            labels: Some(room_labels(a.labels)),
        };
        desktop::set_presence(presence, issued(&mut call)).await;
        Ok(())
    }

    pub(in crate::ffi::commands) async fn desktop_show_message(
        mut call: Call<'_>,
        a: ShowDesktopMessageArgs,
    ) -> HubResult<DesktopShownData> {
        let issued = issued(&mut call);
        let knows = OfAccount::new(call.account()?, call.manager.settings());
        let ask = Ask {
            room_id: a.room_id,
            event_id: a.event_id,
            message: a.message.map(message),
            standing: a.standing_but_for_calls,
            in_place_of_withdrawn: a.in_place_of_withdrawn,
            labels: room_labels(a.labels),
        };
        desktop::started()?.rooms.show(&knows, ask, issued).await
    }

    pub(in crate::ffi::commands) async fn desktop_replace_message(
        mut call: Call<'_>,
        a: ChangeDesktopMessageArgs,
    ) -> HubResult<()> {
        let issued = issued(&mut call);
        let rooms = &desktop::started()?.rooms;
        rooms
            .replace(&message(a.message), room_labels(a.labels), issued)
            .await;
        Ok(())
    }

    pub(in crate::ffi::commands) async fn desktop_withdraw_message(
        mut call: Call<'_>,
        a: WithdrawDesktopMessageArgs,
    ) -> HubResult<()> {
        let issued = issued(&mut call);
        let rooms = &desktop::started()?.rooms;
        rooms
            .withdraw(&a.room_id, &line(a.line), room_labels(a.labels), issued)
            .await;
        Ok(())
    }

    pub(in crate::ffi::commands) async fn desktop_add_own_line(
        mut call: Call<'_>,
        a: DesktopOwnLineArgs,
    ) -> HubResult<()> {
        let issued = issued(&mut call);
        let own = OwnLine {
            account_id: a.account_id,
            room_id: a.room_id,
            conversation: a.conversation,
            text: a.text,
        };
        let rooms = &desktop::started()?.rooms;
        rooms.add_own_line(own, room_labels(a.labels), issued).await;
        Ok(())
    }

    pub(in crate::ffi::commands) async fn desktop_close_room(
        mut call: Call<'_>,
        a: RoomArgs,
    ) -> HubResult<()> {
        let issued = issued(&mut call);
        desktop::started()?.rooms.close(&a.room_id, issued).await;
        Ok(())
    }

    pub(in crate::ffi::commands) async fn desktop_close_all(mut call: Call<'_>) -> HubResult<()> {
        let issued = issued(&mut call);
        desktop::started()?.rooms.close_all(issued).await;
        Ok(())
    }

    pub(in crate::ffi::commands) async fn desktop_show_call(
        mut call: Call<'_>,
        a: ShowDesktopCallArgs,
    ) -> HubResult<bool> {
        let issued = issued(&mut call);
        let notified = NotifiedCall {
            account_id: a.account_id,
            room_id: a.room_id,
            call_id: a.call_id,
        };
        let labels = call_labels(a.labels);
        desktop::shell()
            .show_call(notified, &a.title, &a.body, labels, a.rings_here, issued)
            .await
    }

    pub(in crate::ffi::commands) async fn desktop_close_call(
        mut call: Call<'_>,
        a: DesktopCallArgs,
    ) -> HubResult<()> {
        let issued = issued(&mut call);
        desktop::shell().close_call(&a.call_id, issued).await
    }

    pub(in crate::ffi::commands) async fn unified_push_distributors(
        _call: Call<'_>,
        a: DataDirArgs,
    ) -> HubResult<UnifiedPushDistributorsData> {
        Ok(desktop::unified_push_distributors(&a.data_dir).await)
    }

    pub(in crate::ffi::commands) async fn unified_push_registration(
        _call: Call<'_>,
        a: DataDirArgs,
    ) -> HubResult<UnifiedPushRegistrationData> {
        Ok(desktop::unified_push_registration(&a.data_dir))
    }

    pub(in crate::ffi::commands) async fn unified_push_register(
        _call: Call<'_>,
        a: UnifiedPushRegisterArgs,
    ) -> HubResult<UnifiedPushReachData> {
        Ok(desktop::unified_push_register(&a.data_dir, &a.distributor).await)
    }

    pub(in crate::ffi::commands) async fn unified_push_unregister(
        _call: Call<'_>,
        a: DataDirArgs,
    ) -> HubResult<UnifiedPushReachData> {
        Ok(desktop::unified_push_unregister(&a.data_dir).await)
    }

    pub(in crate::ffi::commands) async fn unified_push_close(_call: Call<'_>) -> HubResult<()> {
        desktop::unified_push_close().await;
        Ok(())
    }
}
