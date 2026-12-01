//! The commands of the messages domain.

use super::{
    Call,
    support::{event_id, non_blank, optional_event_id, room_id},
};
use meteor_dto::{
    AcceptedMessage, ComposerDraftData, DraftArgs, EditMessageArgs, EditPollArgs, ErrorCode,
    ForwardMessagesArgs, ForwardMessagesResultData, HubError, HubResult, PollAnswerArgs, PollArgs,
    PollEditOutcome, PollFields, ReportMessageArgs, RoomEventArgs, RoomOrThreadArgs,
    RoomOrThreadEventArgs, SaveDraftArgs, SendAudioArgs, SendFileArgs, SendImageArgs,
    SendMessageArgs, SendPollArgs, SendStickerArgs, SendVideoArgs, ThreadEventPreviewData,
    ToggleReactionArgs, TransactionArgs,
};
use meteor_matrix::{
    error::Reported,
    media::{
        AttachmentBytes, FileAttachment, ImageAttachment, KeepMetadata, VideoAttachment,
        VideoThumbnailFile, VoiceAttachment,
    },
    send::{OutgoingMentions, OutgoingText, PollDraft, RoomMessages, SendOutcome, SendTarget},
};
use ruma::TransactionId;

fn send_target(timeline: &RoomOrThreadArgs) -> HubResult<SendTarget> {
    Ok(SendTarget {
        room_id: room_id(&timeline.room_id)?,
        thread_root: optional_event_id(timeline.thread_root_event_id.as_deref())?,
    })
}

fn outgoing_text(args: SendMessageArgs) -> OutgoingText {
    OutgoingText {
        body: args.body,
        formatted_body: args.formatted_body,
        mentions: OutgoingMentions {
            user_ids: args.mentions,
            room: args.mentions_room,
        },
        is_emote: args.is_emote,
    }
}

fn poll_draft(poll: PollFields) -> PollDraft {
    PollDraft {
        question: poll.question,
        answers: poll.answers,
        hide_results_until_closed: poll.hide_results_until_closed,
        max_selections: poll.max_selections,
    }
}

pub(super) async fn send_image(call: Call<'_>, args: SendImageArgs) -> HubResult<()> {
    let messages = RoomMessages::new(call.session()?);
    let target = send_target(&args.timeline)?;
    let reply_to = optional_event_id(args.reply_to_event_id.as_deref())?;
    let source = match args.source_path {
        Some(path) => AttachmentBytes::File(path.into()),
        None => AttachmentBytes::Memory(call.payload),
    };
    let image = ImageAttachment {
        file_name: args.file_name,
        mime_type: args.mime_type,
        width: args.width,
        height: args.height,
        caption: non_blank(args.caption),
        send_original: args.send_original,
        spoiler: args.is_spoiler.then(|| non_blank(args.spoiler_reason)),
    };
    Ok(messages
        .send_image(&target, image, source, reply_to.as_deref())
        .await
        .map(|_| ())?)
}

pub(super) async fn send_audio(call: Call<'_>, args: SendAudioArgs) -> HubResult<()> {
    let messages = RoomMessages::new(call.session()?);
    let target = send_target(&args.timeline)?;
    let reply_to = optional_event_id(args.reply_to_event_id.as_deref())?;
    let voice = VoiceAttachment {
        file_name: args.file_name,
        mime_type: args.mime_type,
        path: args.source_path.into(),
        duration_millis: args.duration_millis,
    };
    Ok(messages
        .send_voice(&target, voice, reply_to.as_deref())
        .await
        .map(|_| ())?)
}

pub(super) async fn send_file(call: Call<'_>, args: SendFileArgs) -> HubResult<()> {
    let messages = RoomMessages::new(call.session()?);
    let target = send_target(&args.timeline)?;
    let reply_to = optional_event_id(args.reply_to_event_id.as_deref())?;
    let file = FileAttachment {
        file_name: args.file_name,
        mime_type: args.mime_type,
        path: args.source_path.into(),
        size: args.file_size,
        caption: non_blank(args.caption),
        is_temporary: args.is_temporary,
    };
    Ok(messages
        .send_file(&target, file, reply_to.as_deref())
        .await
        .map(|_| ())?)
}

pub(super) async fn send_video(call: Call<'_>, args: SendVideoArgs) -> HubResult<()> {
    let messages = RoomMessages::new(call.session()?);
    let target = send_target(&args.timeline)?;
    let reply_to = optional_event_id(args.reply_to_event_id.as_deref())?;
    let video = VideoAttachment {
        file: FileAttachment {
            file_name: args.file_name,
            mime_type: args.mime_type,
            path: args.source_path.into(),
            size: args.file_size,
            caption: non_blank(args.caption),
            is_temporary: args.is_temporary,
        },
        width: args.width,
        height: args.height,
        duration_millis: args.duration_millis,
        thumbnail: args.thumbnail.map(|thumbnail| VideoThumbnailFile {
            path: thumbnail.path.into(),
            mime_type: thumbnail.mime_type,
            width: thumbnail.width,
            height: thumbnail.height,
        }),
        keep_metadata: if args.send_original {
            KeepMetadata::Always
        } else {
            KeepMetadata::Never
        },
    };
    Ok(messages
        .send_video(&target, video, reply_to.as_deref())
        .await
        .map(|_| ())?)
}

pub(super) async fn send_message(call: Call<'_>, args: SendMessageArgs) -> HubResult<()> {
    let messages = RoomMessages::new(call.session()?);
    let target = send_target(&args.timeline)?;
    let reply_to = optional_event_id(args.reply_to_event_id.as_deref())?;
    messages.follow_room(&target);
    Ok(messages
        .send_text(&target, outgoing_text(args), reply_to.as_deref())
        .await
        .map(|_| ())?)
}

/// `send_message` of the headless protocol, whose caller wants the event.
pub(super) async fn send_message_accepted(
    call: Call<'_>,
    args: SendMessageArgs,
) -> HubResult<AcceptedMessage> {
    let messages = RoomMessages::new(call.session()?);
    let target = send_target(&args.timeline)?;
    let reply_to = optional_event_id(args.reply_to_event_id.as_deref())?;
    messages.follow_room(&target);
    match messages
        .send_text_and_wait(&target, outgoing_text(args), reply_to.as_deref())
        .await?
    {
        SendOutcome::Sent(event_id) => Ok(AcceptedMessage {
            event_id: event_id.to_string(),
        }),
        SendOutcome::Failed(failure) => Err(failure.failed("Failed to send message").into()),
        SendOutcome::Gone | SendOutcome::Waiting => Err(HubError::new(
            ErrorCode::Unknown,
            "The message was discarded",
        )),
    }
}

pub(super) async fn send_sticker(call: Call<'_>, a: SendStickerArgs) -> HubResult<()> {
    let messages = RoomMessages::new(call.session()?);
    let reply_to = optional_event_id(a.reply_to_event_id.as_deref())?;
    Ok(messages
        .send_sticker(&send_target(&a.timeline)?, &a.image, reply_to.as_deref())
        .await?)
}

pub(super) async fn edit_message(call: Call<'_>, a: EditMessageArgs) -> HubResult<()> {
    let messages = RoomMessages::new(call.session()?);
    let text = OutgoingText {
        body: a.body,
        formatted_body: a.formatted_body,
        mentions: OutgoingMentions {
            user_ids: a.mentions,
            room: a.mentions_room,
        },
        is_emote: false,
    };
    Ok(messages
        .edit_message(&send_target(&a.timeline)?, &event_id(&a.event_id)?, text)
        .await?)
}

pub(super) async fn delete_message(call: Call<'_>, a: RoomOrThreadEventArgs) -> HubResult<()> {
    let messages = RoomMessages::new(call.session()?);
    Ok(messages
        .delete_message(&send_target(&a.timeline)?, &event_id(&a.event_id)?)
        .await?)
}

pub(super) async fn retry_message(call: Call<'_>, a: TransactionArgs) -> HubResult<()> {
    let messages = RoomMessages::new(call.session()?);
    Ok(messages
        .retry(<&TransactionId>::from(a.transaction_id.as_str()))
        .await?)
}

pub(super) async fn discard_unsent_message(call: Call<'_>, a: TransactionArgs) -> HubResult<()> {
    let messages = RoomMessages::new(call.session()?);
    Ok(messages
        .discard(<&TransactionId>::from(a.transaction_id.as_str()))
        .await?)
}

pub(super) async fn report_message(call: Call<'_>, a: ReportMessageArgs) -> HubResult<()> {
    let messages = RoomMessages::new(call.session()?);
    Ok(messages
        .report_message(&room_id(&a.room_id)?, &event_id(&a.event_id)?, a.reason)
        .await?)
}

pub(super) async fn forward_messages(
    call: Call<'_>,
    a: ForwardMessagesArgs,
) -> HubResult<ForwardMessagesResultData> {
    let messages = RoomMessages::new(call.session()?);
    let source = room_id(&a.source_room_id)?;
    Ok(messages
        .forward_messages(&source, &a.source_event_ids, &a.target_room_ids)
        .await?)
}

pub(super) async fn toggle_reaction(call: Call<'_>, a: ToggleReactionArgs) -> HubResult<bool> {
    let messages = RoomMessages::new(call.session()?);
    Ok(messages
        .toggle_reaction(
            &send_target(&a.timeline)?,
            &event_id(&a.event_id)?,
            &a.key,
            a.shortcode.as_deref(),
        )
        .await?)
}

pub(super) async fn send_poll(call: Call<'_>, a: SendPollArgs) -> HubResult<()> {
    let messages = RoomMessages::new(call.session()?);
    Ok(messages
        .send_poll(&send_target(&a.timeline)?, poll_draft(a.poll))
        .await?)
}

pub(super) async fn edit_poll(call: Call<'_>, a: EditPollArgs) -> HubResult<PollEditOutcome> {
    let messages = RoomMessages::new(call.session()?);
    Ok(messages
        .edit_poll(
            &send_target(&a.timeline)?,
            &event_id(&a.poll_event_id)?,
            poll_draft(a.poll),
        )
        .await?)
}

pub(super) async fn end_poll(call: Call<'_>, a: PollArgs) -> HubResult<()> {
    let messages = RoomMessages::new(call.session()?);
    Ok(messages
        .end_poll(&send_target(&a.timeline)?, &event_id(&a.poll_event_id)?)
        .await?)
}

pub(super) async fn toggle_poll_answer(call: Call<'_>, a: PollAnswerArgs) -> HubResult<()> {
    let messages = RoomMessages::new(call.session()?);
    Ok(messages
        .toggle_poll_answer(
            &send_target(&a.timeline)?,
            &event_id(&a.poll_event_id)?,
            a.answer_id,
        )
        .await
        .map(|_| ())?)
}

pub(super) async fn load_composer_draft(
    call: Call<'_>,
    a: DraftArgs,
) -> HubResult<Option<ComposerDraftData>> {
    let messages = RoomMessages::new(call.session()?);
    let thread = optional_event_id(a.thread_root_event_id.as_deref())?;
    Ok(messages
        .queue()
        .load_draft(&room_id(&a.room_id)?, thread.as_deref(), a.slot)
        .await?)
}

pub(super) async fn save_composer_draft(call: Call<'_>, a: SaveDraftArgs) -> HubResult<()> {
    let messages = RoomMessages::new(call.session()?);
    let location = a.location;
    let thread = optional_event_id(location.thread_root_event_id.as_deref())?;
    Ok(messages
        .queue()
        .save_draft(
            &room_id(&location.room_id)?,
            thread.as_deref(),
            location.slot,
            a.draft,
        )
        .await?)
}

pub(super) async fn room_event_preview(
    call: Call<'_>,
    a: RoomEventArgs,
) -> HubResult<Option<ThreadEventPreviewData>> {
    let messages = RoomMessages::new(call.session()?);
    Ok(messages
        .event_preview(&room_id(&a.room_id)?, &event_id(&a.event_id)?)
        .await?)
}

#[cfg(test)]
mod tests {
    use super::{
        EditMessageArgs, EditPollArgs, ForwardMessagesArgs, PollAnswerArgs, PollArgs,
        RoomOrThreadEventArgs, SendMessageArgs, ToggleReactionArgs, TransactionArgs,
    };
    use crate::ffi::commands::support::parse;
    use meteor_dto::ErrorCode;
    use serde::de::DeserializeOwned;
    use serde_json::{Value, json};

    fn refusal<T: DeserializeOwned>(args: Value) -> Option<ErrorCode> {
        parse::<T>(&args.to_string()).err().map(|error| error.code)
    }

    fn with(mut args: Value, key: &str) -> Value {
        args[key] = json!("$other");
        args
    }

    /// Actions find their event in the room's store, whichever timeline
    /// shows it, so none of them takes the focused one.
    #[test]
    fn an_action_on_a_message_takes_no_focused_timeline() {
        let timeline = json!({"roomId": "!r:x", "threadRootEventId": "$root"});
        let on_event = with(timeline.clone(), "eventId");
        let on_poll = with(timeline, "pollEventId");
        let edit = json!({"roomId": "!r:x", "eventId": "$e", "body": "b", "mentions": []});
        let reaction = json!({"roomId": "!r:x", "eventId": "$e", "key": "k"});
        let poll = json!({
            "question": "q",
            "answers": [],
            "hideResultsUntilClosed": false,
            "maxSelections": 1,
        });
        let mut edited_poll = on_poll.clone();
        if let (Some(edited), Some(poll)) = (edited_poll.as_object_mut(), poll.as_object()) {
            edited.extend(poll.clone());
        }
        let answer = with(on_poll.clone(), "answerId");

        assert_eq!(refusal::<RoomOrThreadEventArgs>(on_event.clone()), None);
        assert_eq!(refusal::<EditMessageArgs>(edit.clone()), None);
        assert_eq!(refusal::<ToggleReactionArgs>(reaction.clone()), None);
        assert_eq!(refusal::<EditPollArgs>(edited_poll.clone()), None);
        assert_eq!(refusal::<PollArgs>(on_poll.clone()), None);
        assert_eq!(refusal::<PollAnswerArgs>(answer.clone()), None);

        let invalid = Some(ErrorCode::Invalid);
        let focused = "focusedEventId";
        assert_eq!(
            refusal::<RoomOrThreadEventArgs>(with(on_event, focused)),
            invalid
        );
        assert_eq!(refusal::<EditMessageArgs>(with(edit, focused)), invalid);
        assert_eq!(
            refusal::<ToggleReactionArgs>(with(reaction, focused)),
            invalid
        );
        assert_eq!(refusal::<EditPollArgs>(with(edited_poll, focused)), invalid);
        assert_eq!(refusal::<PollArgs>(with(on_poll, focused)), invalid);
        assert_eq!(refusal::<PollAnswerArgs>(with(answer, focused)), invalid);
    }

    /// A transaction is one of the account's queue, whatever its room.
    #[test]
    fn a_queued_message_is_named_by_its_transaction_alone() {
        let transaction = json!({"transactionId": "t"});
        assert_eq!(refusal::<TransactionArgs>(transaction.clone()), None);
        for key in ["roomId", "threadRootEventId"] {
            assert_eq!(
                refusal::<TransactionArgs>(with(transaction.clone(), key)),
                Some(ErrorCode::Invalid),
                "{key}"
            );
        }
    }

    #[test]
    fn forwarding_names_its_messages_by_room_and_event_alone() {
        let forward = json!({
            "sourceRoomId": "!r:x",
            "sourceEventIds": ["$e"],
            "targetRoomIds": ["!t:x"],
        });
        assert_eq!(refusal::<ForwardMessagesArgs>(forward.clone()), None);
        for key in ["sourceThreadRootEventId", "sourceFocusedEventId"] {
            assert_eq!(
                refusal::<ForwardMessagesArgs>(with(forward.clone(), key)),
                Some(ErrorCode::Invalid),
                "{key}"
            );
        }
    }

    #[test]
    fn a_flattened_timeline_still_reads_its_own_fields_and_refuses_others() {
        let message = json!({
            "roomId": "!r:x",
            "threadRootEventId": "$root",
            "body": "b",
            "mentions": [],
        });
        let read = parse::<SendMessageArgs>(&message.to_string()).ok();
        assert_eq!(
            read.and_then(|args| args.timeline.thread_root_event_id),
            Some("$root".to_owned())
        );
        assert_eq!(
            refusal::<SendMessageArgs>(with(message, "noSuchArgument")),
            Some(ErrorCode::Invalid)
        );
    }
}
