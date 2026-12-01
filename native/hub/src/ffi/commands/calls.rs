//! The commands of the calls domain.

use super::Call;
use meteor_dto::HubResult;
use meteor_dto::{
    CallLogArgs, CallLogPageData, CallMediaKeyData, CallSessionData, CallSlotOpenedData,
    CallTokenData, IncomingCallData, JoinCallArgs, RoomArgs, RoomEventArgs,
};
use meteor_matrix::ops;

pub(super) async fn call_session(call: Call<'_>, args: RoomArgs) -> HubResult<CallSessionData> {
    Ok(ops::call_session(call.account()?, &args.room_id).await?)
}

pub(super) async fn join_call(call: Call<'_>, args: JoinCallArgs) -> HubResult<()> {
    ops::join_call(call.account()?, &args.room_id, args.intent).await?;
    Ok(())
}

pub(super) async fn leave_call(call: Call<'_>, args: RoomArgs) -> HubResult<()> {
    ops::leave_call(call.account()?, &args.room_id).await?;
    Ok(())
}

pub(super) async fn leave_all_calls(call: Call<'_>) -> HubResult<()> {
    call.manager.leave_all_calls().await;
    Ok(())
}

pub(super) async fn open_call_slot(
    call: Call<'_>,
    args: RoomArgs,
) -> HubResult<CallSlotOpenedData> {
    Ok(ops::open_call_slot(call.account()?, &args.room_id).await?)
}

pub(super) async fn call_livekit_token(call: Call<'_>, args: RoomArgs) -> HubResult<CallTokenData> {
    Ok(ops::call_livekit_token(call.account()?, &args.room_id).await?)
}

pub(super) async fn call_media_keys(
    call: Call<'_>,
    args: RoomArgs,
) -> HubResult<Vec<CallMediaKeyData>> {
    Ok(ops::call_media_keys(call.account()?, &args.room_id).await?)
}

pub(super) async fn call_media_connected(call: Call<'_>, args: RoomArgs) -> HubResult<()> {
    ops::call_media_connected(call.account()?, &args.room_id).await?;
    Ok(())
}

pub(super) async fn own_calls(call: Call<'_>) -> HubResult<Vec<CallSessionData>> {
    Ok(ops::own_calls(call.account()?).await?)
}

pub(super) async fn ongoing_calls(call: Call<'_>) -> HubResult<Vec<CallSessionData>> {
    Ok(ops::ongoing_calls(call.account()?).await?)
}

pub(super) async fn call_log(call: Call<'_>, args: CallLogArgs) -> HubResult<CallLogPageData> {
    Ok(ops::call_log(
        call.account()?,
        args.before,
        args.limit,
        args.missed_only,
        args.query,
    )
    .await?)
}

pub(super) async fn hide_call_log_entry(call: Call<'_>, args: RoomEventArgs) -> HubResult<()> {
    ops::hide_call_log_entry(call.account()?, &args.room_id, &args.event_id).await?;
    Ok(())
}

pub(super) async fn mark_missed_calls_seen(call: Call<'_>) -> HubResult<()> {
    ops::mark_missed_calls_seen(call.account()?).await?;
    Ok(())
}

pub(super) async fn unseen_missed_calls(call: Call<'_>) -> HubResult<u64> {
    Ok(ops::unseen_missed_calls(call.account()?).await?)
}

pub(super) async fn incoming_calls(call: Call<'_>) -> HubResult<Vec<IncomingCallData>> {
    Ok(ops::incoming_calls(call.account()?).await?)
}

pub(super) async fn answer_call(call: Call<'_>, args: RoomEventArgs) -> HubResult<bool> {
    Ok(ops::answer_call(call.account()?, &args.room_id, &args.event_id).await?)
}

pub(super) async fn decline_call(call: Call<'_>, args: RoomEventArgs) -> HubResult<()> {
    ops::decline_call(call.account()?, &args.room_id, &args.event_id).await?;
    Ok(())
}
