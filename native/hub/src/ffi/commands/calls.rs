//! The commands of the calls domain.

use super::{
    Call, Routed,
    support::{parse, unit},
};
use crate::ffi::runtime::CommandOutput;
use meteor_dto::{CallIntentData, CallLogPositionData};
use meteor_matrix::ops;
use serde::Deserialize;

pub(super) fn dispatch(call: Call<'_>) -> Routed<'_> {
    match call.name {
        "call_session" => Ok(Box::pin(async move {
            let args: RoomArgs = parse(call.args)?;
            CommandOutput::json(&ops::call_session(call.account()?, &args.room_id).await?)
        })),
        "join_call" => Ok(Box::pin(async move {
            let args: JoinCallArgs = parse(call.args)?;
            ops::join_call(call.account()?, &args.room_id, args.intent).await?;
            unit()
        })),
        "leave_call" => Ok(Box::pin(async move {
            let args: RoomArgs = parse(call.args)?;
            ops::leave_call(call.account()?, &args.room_id).await?;
            unit()
        })),
        "leave_all_calls" => Ok(Box::pin(async move {
            call.manager.leave_all_calls().await;
            unit()
        })),
        "open_call_slot" => Ok(Box::pin(async move {
            let args: RoomArgs = parse(call.args)?;
            CommandOutput::json(&ops::open_call_slot(call.account()?, &args.room_id).await?)
        })),
        "call_livekit_token" => Ok(Box::pin(async move {
            let args: RoomArgs = parse(call.args)?;
            CommandOutput::json(&ops::call_livekit_token(call.account()?, &args.room_id).await?)
        })),
        "call_media_keys" => Ok(Box::pin(async move {
            let args: RoomArgs = parse(call.args)?;
            CommandOutput::json(&ops::call_media_keys(call.account()?, &args.room_id).await?)
        })),
        "call_media_connected" => Ok(Box::pin(async move {
            let args: RoomArgs = parse(call.args)?;
            ops::call_media_connected(call.account()?, &args.room_id).await?;
            unit()
        })),
        "own_calls" => Ok(Box::pin(async move {
            CommandOutput::json(&ops::own_calls(call.account()?).await?)
        })),
        "ongoing_calls" => Ok(Box::pin(async move {
            CommandOutput::json(&ops::ongoing_calls(call.account()?).await?)
        })),
        "call_log" => Ok(Box::pin(async move {
            let args: CallLogArgs = parse(call.args)?;
            CommandOutput::json(
                &ops::call_log(
                    call.account()?,
                    args.before,
                    args.limit,
                    args.missed_only,
                    args.query,
                )
                .await?,
            )
        })),
        "hide_call_log_entry" => Ok(Box::pin(async move {
            let args: RingArgs = parse(call.args)?;
            ops::hide_call_log_entry(call.account()?, &args.room_id, &args.event_id).await?;
            unit()
        })),
        "mark_missed_calls_seen" => Ok(Box::pin(async move {
            ops::mark_missed_calls_seen(call.account()?).await?;
            unit()
        })),
        "unseen_missed_calls" => Ok(Box::pin(async move {
            CommandOutput::json(&ops::unseen_missed_calls(call.account()?).await?)
        })),
        "incoming_calls" => Ok(Box::pin(async move {
            CommandOutput::json(&ops::incoming_calls(call.account()?).await?)
        })),
        "answer_call" => Ok(Box::pin(async move {
            let args: RingArgs = parse(call.args)?;
            CommandOutput::json(
                &ops::answer_call(call.account()?, &args.room_id, &args.event_id).await?,
            )
        })),
        "decline_call" => Ok(Box::pin(async move {
            let args: RingArgs = parse(call.args)?;
            ops::decline_call(call.account()?, &args.room_id, &args.event_id).await?;
            unit()
        })),
        _ => Err(call),
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RoomArgs {
    room_id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct JoinCallArgs {
    room_id: String,
    intent: CallIntentData,
}

/// A call by the event it rang with, or its first event.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RingArgs {
    room_id: String,
    event_id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct CallLogArgs {
    before: Option<CallLogPositionData>,
    limit: u32,
    #[serde(default)]
    missed_only: bool,
    query: Option<String>,
}
