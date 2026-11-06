//! Command dispatcher behind `meteor_command`.
//!
//! Each command is identified by a snake_case name, takes a camelCase JSON
//! argument object (plus an optional raw byte payload for uploads) and resolves
//! to a [`CommandOutput`] or a [`HubError`]. The Dart counterpart is
//! `lib/services/native/hub.dart`; keep names and shapes in sync.

use super::runtime::CommandOutput;
use crate::client;
use crate::dto::{
    BrowserLoginPage, ComposerDraftData, ComposerDraftSlotData, FavouriteOrderData,
    HistoryVisibilityData, ImagePackImageData, JoinRuleData, MessageSearchFilterData,
    NewRoomAccessData, PowerLevelActionData, RoomMediaItemData, RoomMediaPageDirection,
    RoomNotificationModeData, SpaceJoinActionData,
};
use crate::error::{ErrorCode, HubError};
use futures_util::future::BoxFuture;
use serde::{Deserialize, Serialize, de::DeserializeOwned};

type CommandResult = Result<CommandOutput, HubError>;

/// Each command runs as its own boxed future. In one `async` match, the
/// locals of every command would share a single poll frame, about 1 MiB in
/// debug builds, which then sits under the deepest SDK call of each command.
pub(super) fn dispatch<'a>(
    name: &'a str,
    args: &'a str,
    payload: Vec<u8>,
) -> BoxFuture<'a, CommandResult> {
    match name {
        "configure_storage" => Box::pin(async move {
            let a: StorageArgs = parse(args)?;
            // Before the session is restored, so the first timelines and
            // previews already follow it.
            client::set_hide_unknown_events(a.hide_unknown_events).await;
            client::set_send_read_receipts(a.send_read_receipts);
            client::configure_app_data_dir(a.data_dir).await;
            unit()
        }),
        "probe_login_types" => Box::pin(async move {
            let a: ServerArgs = parse(args)?;
            let response = client::probe_login_types(a.server_name_or_url).await;
            if response.success {
                CommandOutput::json(&response)
            } else {
                Err(response
                    .error
                    .unwrap_or_else(|| HubError::new(ErrorCode::Unknown, "Failed to probe server")))
            }
        }),
        "login" => Box::pin(async move {
            let a: LoginArgs = parse(args)?;
            let response =
                client::login(a.homeserver_url, a.username, a.password, a.expected_user_id).await;
            flag(response.success, response.error, "Login failed")
        }),
        "logout" => Box::pin(async move {
            client::logout().await;
            unit()
        }),
        "list_accounts" => {
            Box::pin(async move { CommandOutput::json(&client::list_accounts().await) })
        }
        "chat_background_dir" => {
            Box::pin(async move { CommandOutput::json(&client::chat_background_dir()?) })
        }
        "switch_account" => Box::pin(async move {
            let a: AccountArgs = parse(args)?;
            client::switch_account(a.account_id).await.unit()
        }),
        "remove_account" => Box::pin(async move {
            let a: AccountArgs = parse(args)?;
            client::remove_account(a.account_id).await.unit()
        }),
        "oauth_login" => Box::pin(async move {
            let a: OAuthLoginArgs = parse(args)?;
            let url =
                client::oauth_login(a.server_name_or_url, a.expected_user_id, a.callback_page)
                    .await?;
            CommandOutput::json(&url)
        }),
        "sso_login" => Box::pin(async move {
            let a: SsoLoginArgs = parse(args)?;
            let url = client::sso_login(
                a.server_name_or_url,
                a.idp_id,
                a.expected_user_id,
                a.callback_page,
            )
            .await?;
            CommandOutput::json(&url)
        }),
        "sso_provider_icon" => Box::pin(async move {
            let a: SsoProviderIconArgs = parse(args)?;
            let icon = client::sso_provider_icon(a.homeserver_url, a.mxc_uri).await;
            Ok(CommandOutput::bytes(icon.unwrap_or_default()))
        }),
        "oauth_abort_login" => Box::pin(async move {
            let a: BrowserLoginAttemptArgs = parse(args)?;
            client::oauth_abort_login(a.attempt).await;
            unit()
        }),
        "oauth_redirect" => Box::pin(async move {
            let a: OAuthRedirectArgs = parse(args)?;
            client::oauth_complete_from_redirect(a.attempt, a.redirect_url).await;
            unit()
        }),

        "room_list" => {
            Box::pin(async move { CommandOutput::json(&client::current_room_list().await) })
        }
        "room_avatar" => Box::pin(async move {
            let a: RoomAvatarArgs = parse(args)?;
            client::get_room_avatar(&a.room_id, &a.avatar_url, a.width, a.height)
                .await
                .optional_bytes()
        }),
        "account_avatar" => Box::pin(async move {
            let a: AccountAvatarArgs = parse(args)?;
            client::get_account_avatar(&a.avatar_url, a.width, a.height)
                .await
                .optional_bytes()
        }),
        "accept_room_invite" => Box::pin(async move {
            let a: RoomArgs = parse(args)?;
            client::accept_room_invite(&a.room_id).await.unit()
        }),
        "reject_room_invite" => Box::pin(async move {
            let a: RoomArgs = parse(args)?;
            client::reject_room_invite(&a.room_id).await.unit()
        }),
        "leave_room" => Box::pin(async move {
            let a: RoomArgs = parse(args)?;
            client::leave_joined_room(&a.room_id).await.unit()
        }),
        "report_room" => Box::pin(async move {
            let a: ReportRoomArgs = parse(args)?;
            client::report_room(&a.room_id, &a.reason).await.unit()
        }),
        "set_room_pinned" => Box::pin(async move {
            let a: SetRoomPinnedArgs = parse(args)?;
            client::set_room_pinned(&a.room_id, a.is_pinned)
                .await
                .unit()
        }),
        "set_room_favourite_orders" => Box::pin(async move {
            let a: SetRoomFavouriteOrdersArgs = parse(args)?;
            client::set_room_favourite_orders(&a.orders).await.unit()
        }),
        "set_room_folders" => Box::pin(async move {
            let a: SetRoomFoldersArgs = parse(args)?;
            client::set_room_folders(&a.room_id, &a.added, &a.removed)
                .await
                .unit()
        }),
        "save_room_folder" => Box::pin(async move {
            let a: SaveRoomFolderArgs = parse(args)?;
            client::save_room_folder(
                a.previous_name.as_deref(),
                &a.name,
                &a.added_room_ids,
                &a.removed_room_ids,
            )
            .await
            .unit()
        }),
        "interrupted_room_folder_save" => Box::pin(async move {
            let a: InterruptedRoomFolderSaveArgs = parse(args)?;
            CommandOutput::json(&client::interrupted_room_folder_save(&a.previous_name).await?)
        }),
        "delete_room_folder" => Box::pin(async move {
            let a: DeleteRoomFolderArgs = parse(args)?;
            client::delete_room_folder(&a.name).await.unit()
        }),
        "set_room_notification_mode" => Box::pin(async move {
            let a: SetRoomNotificationModeArgs = parse(args)?;
            client::set_room_notification_mode(&a.room_id, a.mode)
                .await
                .unit()
        }),
        "set_room_marked_unread" => Box::pin(async move {
            let a: SetRoomMarkedUnreadArgs = parse(args)?;
            client::set_room_marked_unread(&a.room_id, a.unread)
                .await
                .unit()
        }),
        "set_room_direct" => Box::pin(async move {
            let a: SetRoomDirectArgs = parse(args)?;
            client::set_room_direct(&a.room_id, a.is_direct)
                .await
                .unit()
        }),
        "create_room" => Box::pin(async move {
            let a: CreateRoomArgs = parse(args)?;
            let room_id = client::create_group_room(
                a.name,
                a.topic,
                a.room_alias_name,
                a.invite_user_ids,
                a.access,
                a.is_encrypted,
                a.parent_space_id,
            )
            .await?;
            CommandOutput::json(&room_id)
        }),
        "create_direct_chat" => Box::pin(async move {
            let a: UserArgs = parse(args)?;
            let room_id = client::create_direct_chat(a.user_id).await?;
            CommandOutput::json(&room_id)
        }),
        "invite_user_to_room" => Box::pin(async move {
            let a: RoomUserArgs = parse(args)?;
            client::invite_user_to_room(&a.room_id, &a.user_id)
                .await
                .unit()
        }),
        "kick_room_member" => Box::pin(async move {
            let a: RoomMemberModerationArgs = parse(args)?;
            client::kick_room_member(&a.room_id, &a.user_id, a.reason)
                .await
                .unit()
        }),
        "ban_room_member" => Box::pin(async move {
            let a: RoomMemberModerationArgs = parse(args)?;
            client::ban_room_member(&a.room_id, &a.user_id, a.reason)
                .await
                .unit()
        }),
        "knock_requests" => Box::pin(async move {
            let a: RoomArgs = parse(args)?;
            CommandOutput::json(&client::room_knock_requests(&a.room_id))
        }),
        "accept_knock_request" => Box::pin(async move {
            let a: KnockRequestArgs = parse(args)?;
            client::accept_knock_request(&a.room_id, &a.user_id)
                .await
                .unit()
        }),
        "decline_knock_request" => Box::pin(async move {
            let a: DeclineKnockRequestArgs = parse(args)?;
            client::decline_knock_request(&a.room_id, &a.user_id, a.reason, a.ban)
                .await
                .unit()
        }),
        "mark_knock_requests_seen" => Box::pin(async move {
            let a: MarkKnockRequestsSeenArgs = parse(args)?;
            client::mark_knock_requests_seen(&a.room_id, a.user_ids)
                .await
                .unit()
        }),
        "unban_room_member" => Box::pin(async move {
            let a: RoomUserArgs = parse(args)?;
            client::unban_room_member(&a.room_id, &a.user_id)
                .await
                .unit()
        }),
        "set_room_member_power_level" => Box::pin(async move {
            let a: SetRoomMemberPowerLevelArgs = parse(args)?;
            client::set_room_member_power_level(&a.room_id, &a.user_id, a.power_level)
                .await
                .unit()
        }),
        "room_power_level_settings" => Box::pin(async move {
            let a: RoomArgs = parse(args)?;
            CommandOutput::json(&client::room_power_level_settings(&a.room_id).await?)
        }),
        "set_room_power_level_threshold" => Box::pin(async move {
            let a: SetRoomPowerLevelThresholdArgs = parse(args)?;
            client::set_room_power_level_threshold(&a.room_id, a.action, a.power_level)
                .await
                .unit()
        }),
        "room_members" => Box::pin(async move {
            let a: RoomArgs = parse(args)?;
            let members = client::get_room_members(&a.room_id).await?;
            CommandOutput::json(&members)
        }),
        "room_member_profiles" => Box::pin(async move {
            let a: RoomMemberProfilesArgs = parse(args)?;
            CommandOutput::json(&client::get_room_member_profiles(&a.room_id, &a.user_ids).await?)
        }),
        "room_details" => Box::pin(async move {
            let a: RoomArgs = parse(args)?;
            let details = client::get_room_details(&a.room_id).await?;
            CommandOutput::json(&details)
        }),
        "search_index_coverage" => Box::pin(async move {
            let a: RoomArgs = parse(args)?;
            CommandOutput::json(&client::search_index_coverage(&a.room_id).await?)
        }),
        "set_my_room_nickname" => Box::pin(async move {
            let a: SetMyRoomNicknameArgs = parse(args)?;
            client::set_my_room_nickname(&a.room_id, a.nickname)
                .await
                .unit()
        }),
        "set_room_name" => Box::pin(async move {
            let a: SetRoomNameArgs = parse(args)?;
            client::set_room_name(&a.room_id, a.name).await.unit()
        }),
        "set_room_topic" => Box::pin(async move {
            let a: SetRoomTopicArgs = parse(args)?;
            client::set_room_topic(&a.room_id, a.topic).await.unit()
        }),
        "set_room_avatar" => Box::pin(async move {
            let a: SetRoomAvatarArgs = parse(args)?;
            client::set_room_avatar(&a.room_id, a.content_type, payload)
                .await
                .unit()
        }),
        "remove_room_avatar" => Box::pin(async move {
            let a: RoomArgs = parse(args)?;
            client::remove_room_avatar(&a.room_id).await.unit()
        }),
        "room_security_settings" => Box::pin(async move {
            let a: RoomArgs = parse(args)?;
            CommandOutput::json(&client::room_security_settings(&a.room_id).await?)
        }),
        "set_room_join_rule" => Box::pin(async move {
            let a: SetRoomJoinRuleArgs = parse(args)?;
            client::set_room_join_rule(&a.room_id, a.join_rule, a.allowed_space_ids)
                .await
                .unit()
        }),
        "set_room_history_visibility" => Box::pin(async move {
            let a: SetRoomHistoryVisibilityArgs = parse(args)?;
            client::set_room_history_visibility(&a.room_id, a.history_visibility)
                .await
                .unit()
        }),
        "enable_room_encryption" => Box::pin(async move {
            let a: RoomArgs = parse(args)?;
            client::enable_room_encryption(&a.room_id).await.unit()
        }),
        "set_room_directory_visibility" => Box::pin(async move {
            let a: SetRoomDirectoryVisibilityArgs = parse(args)?;
            client::set_room_directory_visibility(&a.room_id, a.published)
                .await
                .unit()
        }),
        "add_room_alias" => Box::pin(async move {
            let a: AddRoomAliasArgs = parse(args)?;
            CommandOutput::json(&client::add_room_alias(&a.room_id, &a.localpart).await?)
        }),
        "remove_room_alias" => Box::pin(async move {
            let a: RoomAliasArgs = parse(args)?;
            client::remove_room_alias(&a.room_id, &a.alias).await.unit()
        }),
        "set_room_canonical_alias" => Box::pin(async move {
            let a: SetRoomCanonicalAliasArgs = parse(args)?;
            client::set_room_canonical_alias(&a.room_id, a.alias)
                .await
                .unit()
        }),
        "mark_room_as_read" => Box::pin(async move {
            let a: RoomArgs = parse(args)?;
            client::mark_room_as_read(&a.room_id).await.unit()
        }),
        "mark_room_read_up_to" => Box::pin(async move {
            let a: MarkRoomReadUpToArgs = parse(args)?;
            client::mark_room_read_up_to(&a.room_id, &a.event_id, a.reached_latest)
                .await
                .unit()
        }),
        "room_unread_mentions" => Box::pin(async move {
            let a: RoomArgs = parse(args)?;
            CommandOutput::json(&client::room_unread_mentions(&a.room_id).await?)
        }),
        "jump_to_date_supported" => {
            Box::pin(async move { CommandOutput::json(&client::jump_to_date_supported().await?) })
        }
        "room_event_at" => Box::pin(async move {
            let a: RoomEventAtArgs = parse(args)?;
            CommandOutput::json(&client::room_event_at(&a.room_id, a.timestamp_ms).await?)
        }),
        "timeline_unloaded_oldest_unread_event" => Box::pin(async move {
            let a: RoomArgs = parse(args)?;
            CommandOutput::json(&client::unloaded_oldest_unread_event(&a.room_id).await?)
        }),

        "timeline_open" => Box::pin(async move {
            let a: TimelineArgs = parse(args)?;
            // Dart sends the read receipt itself once it has the first
            // snapshot; doing it here as well would race that request and
            // turn its error into the SDK's opaque "concurrent request failed".
            client::open_room_timeline(a.target()).await?;
            unit()
        }),
        "timeline_close" => Box::pin(async move {
            let a: RoomArgs = parse(args)?;
            client::close_timeline(client::TimelineTarget::room(&a.room_id)).await;
            unit()
        }),
        "thread_timeline_close" => Box::pin(async move {
            let a: ThreadArgs = parse(args)?;
            client::close_timeline(client::TimelineTarget::thread(
                &a.room_id,
                &a.thread_root_event_id,
            ))
            .await;
            unit()
        }),
        "focused_timeline_open" => Box::pin(async move {
            let a: FocusedTimelineArgs = parse(args)?;
            CommandOutput::json(&client::open_focused_timeline(a.target()).await?)
        }),
        "focused_timeline_close" => Box::pin(async move {
            let a: FocusedTimelineArgs = parse(args)?;
            client::close_timeline(a.target()).await;
            unit()
        }),
        "room_threads" => Box::pin(async move {
            let a: RoomThreadsArgs = parse(args)?;
            CommandOutput::json(&client::room_threads(&a.room_id, a.load_more).await?)
        }),
        "thread_latest_reply" => Box::pin(async move {
            let a: ThreadArgs = parse(args)?;
            CommandOutput::json(
                &client::thread_latest_reply(&a.room_id, &a.thread_root_event_id).await?,
            )
        }),
        "load_composer_draft" => Box::pin(async move {
            let a: DraftArgs = parse(args)?;
            CommandOutput::json(
                &client::load_composer_draft(&a.room_id, a.thread_root_event_id.as_deref(), a.slot)
                    .await?,
            )
        }),
        "save_composer_draft" => Box::pin(async move {
            let a: SaveDraftArgs = parse(args)?;
            client::save_composer_draft(
                &a.location.room_id,
                a.location.thread_root_event_id.as_deref(),
                a.location.slot,
                a.draft,
            )
            .await
            .unit()
        }),
        "room_event_preview" => Box::pin(async move {
            let a: RoomEventPreviewArgs = parse(args)?;
            CommandOutput::json(&client::room_event_preview(&a.room_id, &a.event_id).await?)
        }),
        "retry_room_decryption" => Box::pin(async move {
            let a: RoomArgs = parse(args)?;
            client::retry_room_decryption(&a.room_id).await.unit()
        }),
        "timeline_load_previous" => Box::pin(async move {
            let a: TimelinePageArgs = parse(args)?;
            let reached_start =
                client::load_previous_room_messages(a.timeline.target(), a.limit).await?;
            CommandOutput::json(&reached_start)
        }),
        "timeline_fetch_reply_details" => Box::pin(async move {
            let a: RoomEventArgs = parse(args)?;
            let held = client::fetch_reply_details(a.timeline.target(), &a.event_id).await?;
            CommandOutput::json(&held)
        }),
        "timeline_load_next" => Box::pin(async move {
            let a: TimelinePageArgs = parse(args)?;
            let reached_end = client::load_next_room_messages(a.timeline.target(), a.limit).await?;
            CommandOutput::json(&reached_end)
        }),
        "message_search" => Box::pin(async move {
            let a: MessageSearchArgs = parse(args)?;
            CommandOutput::json(
                &client::search_room_messages(client::MessageSearchRequest {
                    room_id: &a.room_id,
                    query: &a.query,
                    filter: &a.filter,
                    anchor_message_id: a.anchor_message_id.as_deref(),
                    limit: a.limit,
                    search_backwards_limit: a.search_backwards_limit,
                    use_server_search: a.use_server_search,
                    use_local_index: a.use_local_index,
                    server_next_batch: a.server_next_batch.as_deref(),
                })
                .await?,
            )
        }),
        "message_search_cancel" => Box::pin(async move {
            let a: RoomArgs = parse(args)?;
            client::cancel_message_search(&a.room_id);
            unit()
        }),
        "room_media_page" => Box::pin(async move {
            let a: RoomMediaPageArgs = parse(args)?;
            let page = client::load_room_media_page(
                &a.room_id,
                a.anchor_message_id.as_deref(),
                a.direction,
                a.limit,
            )
            .await?;
            CommandOutput::json(&RoomMediaPage {
                items: page.items,
                reached_boundary: page.reached_boundary,
            })
        }),
        "room_media_history" => Box::pin(async move {
            let a: RoomMediaHistoryArgs = parse(args)?;
            let page =
                client::load_room_media_history(&a.room_id, a.from.as_deref(), a.limit).await?;
            CommandOutput::json(&page)
        }),

        "message_image" => Box::pin(async move {
            let a: MessageImageArgs = parse(args)?;
            client::get_message_image(
                &a.room_id,
                &a.image_source,
                a.image_thumbnail_source.as_deref(),
                client::MessageImageFormat {
                    width: a.width,
                    height: a.height,
                    original: a.original,
                    animated: a.animated,
                },
                a.refetch,
            )
            .await
            .optional_bytes()
        }),
        "mxc_image" => Box::pin(async move {
            let a: MxcImageArgs = parse(args)?;
            client::get_mxc_image(&a.url, a.width, a.height, a.original, a.refetch)
                .await
                .optional_bytes()
        }),
        "message_media_file" => Box::pin(async move {
            let a: MessageMediaFileArgs = parse(args)?;
            let file = client::media_file(
                &a.room_id,
                a.media_source,
                a.file_name,
                a.mime_type,
                a.declared_size,
                a.max_bytes,
            )
            .await?;
            CommandOutput::json(&file)
        }),
        "message_media_file_release" => Box::pin(async move {
            let a: MessageMediaFileReleaseArgs = parse(args)?;
            client::release_media_file(a.lease);
            Ok(CommandOutput::default())
        }),
        "message_file_download" => Box::pin(async move {
            let a: MessageFileDownloadArgs = parse(args)?;
            let id = client::start_file_download(
                &a.room_id,
                a.file_source,
                a.destination_path,
                a.file_name,
                a.declared_size,
            )
            .await?;
            CommandOutput::json(&id)
        }),
        "transfer_list" => Box::pin(async move { CommandOutput::json(&client::list_transfers()?) }),
        "transfer_cancel" => Box::pin(async move {
            let a: TransferArgs = parse(args)?;
            CommandOutput::json(&client::cancel_transfer(&a.transfer_id).await?)
        }),
        "transfer_retry" => Box::pin(async move {
            let a: TransferArgs = parse(args)?;
            client::retry_transfer(&a.transfer_id).await.unit()
        }),
        "transfer_dismiss" => Box::pin(async move {
            let a: TransferArgs = parse(args)?;
            client::dismiss_transfer(&a.transfer_id).unit()
        }),

        "send_message" => Box::pin(async move {
            let a: SendMessageArgs = parse(args)?;
            client::send_room_message(
                a.timeline.target(),
                client::OutgoingText {
                    body: a.body,
                    formatted_body: a.formatted_body,
                    mentions: a.mentions,
                    is_emote: a.is_emote,
                },
                a.reply_to_event_id,
            )
            .await
            .unit()
        }),
        "send_image" => Box::pin(async move {
            let a: SendImageArgs = parse(args)?;
            let caption = non_blank(a.caption);
            let source = match a.source_path {
                Some(path) => client::AttachmentBytes::File(path.into()),
                None => client::AttachmentBytes::Memory(payload),
            };
            if a.is_spoiler {
                let image = client::SpoilerImage {
                    file_name: a.file_name,
                    mime_type: a.mime_type,
                    width: a.width,
                    height: a.height,
                    caption,
                    spoiler: client::MediaSpoiler {
                        reason: non_blank(a.spoiler_reason),
                    },
                    send_original: a.send_original,
                };
                return client::send_room_spoiler_image(
                    a.timeline.target(),
                    image,
                    source,
                    a.reply_to_event_id,
                )
                .await
                .unit();
            }
            client::send_room_image(
                a.timeline.target(),
                client::ImageAttachment {
                    file_name: a.file_name,
                    mime_type: a.mime_type,
                    width: a.width,
                    height: a.height,
                    caption,
                    send_original: a.send_original,
                },
                source,
                a.reply_to_event_id,
            )
            .await
            .unit()
        }),
        "send_audio" => Box::pin(async move {
            let a: SendAudioArgs = parse(args)?;
            client::send_room_audio(
                a.timeline.target(),
                a.file_name,
                a.mime_type,
                a.source_path,
                a.duration_millis,
                a.reply_to_event_id,
            )
            .await
            .unit()
        }),
        "send_file" => Box::pin(async move {
            let a: SendFileArgs = parse(args)?;
            client::send_room_file(
                a.timeline.target(),
                a.file_name,
                a.mime_type,
                a.source_path,
                a.file_size,
                non_blank(a.caption),
                a.reply_to_event_id,
            )
            .await
            .unit()
        }),
        "send_video" => Box::pin(async move {
            let a: SendVideoArgs = parse(args)?;
            client::send_room_video(
                a.timeline.target(),
                client::VideoAttachment {
                    file_name: a.file_name,
                    mime_type: a.mime_type,
                    source_path: a.source_path,
                    file_size: a.file_size,
                    width: a.width,
                    height: a.height,
                    duration_millis: a.duration_millis,
                    thumbnail: a.thumbnail.map(|thumbnail| client::VideoThumbnailFile {
                        path: thumbnail.path,
                        mime_type: thumbnail.mime_type,
                        width: thumbnail.width,
                        height: thumbnail.height,
                    }),
                    caption: non_blank(a.caption),
                },
                a.reply_to_event_id,
            )
            .await
            .unit()
        }),
        "edit_message" => Box::pin(async move {
            let a: EditMessageArgs = parse(args)?;
            client::edit_room_message(
                a.timeline.target(),
                &a.event_id,
                a.body,
                a.formatted_body,
                a.mentions,
            )
            .await
            .unit()
        }),
        "delete_message" => Box::pin(async move {
            let a: RoomEventArgs = parse(args)?;
            client::delete_room_message(a.timeline.target(), &a.event_id)
                .await
                .unit()
        }),
        "retry_message" => Box::pin(async move {
            let a: RoomTransactionArgs = parse(args)?;
            client::retry_room_message(a.timeline.target(), &a.transaction_id)
                .await
                .unit()
        }),
        "discard_unsent_message" => Box::pin(async move {
            let a: RoomTransactionArgs = parse(args)?;
            client::discard_unsent_room_message(a.timeline.target(), &a.transaction_id)
                .await
                .unit()
        }),
        "report_message" => Box::pin(async move {
            let a: ReportMessageArgs = parse(args)?;
            client::report_room_message(&a.room_id, &a.event_id, a.reason)
                .await
                .unit()
        }),
        "forward_messages" => Box::pin(async move {
            let a: ForwardMessagesArgs = parse(args)?;
            let result = client::forward_room_messages(
                client::TimelineTarget {
                    room_id: &a.source_room_id,
                    thread_root_event_id: a.source_thread_root_event_id.as_deref(),
                    focused_event_id: a.source_focused_event_id.as_deref(),
                },
                &a.source_event_ids,
                &a.target_room_ids,
            )
            .await?;
            CommandOutput::json(&result)
        }),
        "pin_message" => Box::pin(async move {
            let a: RoomEventArgs = parse(args)?;
            client::pin_room_message(&a.timeline.room_id, &a.event_id)
                .await
                .unit()
        }),
        "unpin_message" => Box::pin(async move {
            let a: RoomEventArgs = parse(args)?;
            client::unpin_room_message(&a.timeline.room_id, &a.event_id)
                .await
                .unit()
        }),
        "message_edit_history" => Box::pin(async move {
            let a: MessageEditHistoryArgs = parse(args)?;
            CommandOutput::json(
                &client::message_edit_history(
                    &a.room_id,
                    &a.event_id,
                    a.shown_edit_event_id.as_deref(),
                )
                .await?,
            )
        }),
        "pinned_messages" => Box::pin(async move {
            let a: RoomArgs = parse(args)?;
            CommandOutput::json(&client::room_pinned_messages(&a.room_id).await?)
        }),
        "typing_users" => Box::pin(async move {
            let a: RoomArgs = parse(args)?;
            CommandOutput::json(&client::room_typing_users(&a.room_id))
        }),
        "all_typing_users" => {
            Box::pin(async move { CommandOutput::json(&client::all_typing_users()) })
        }
        "send_typing_notice" => Box::pin(async move {
            let a: SendTypingNoticeArgs = parse(args)?;
            client::send_typing_notice(&a.room_id, a.typing)
                .await
                .unit()
        }),
        "toggle_reaction" => Box::pin(async move {
            let a: ToggleReactionArgs = parse(args)?;
            let added = client::toggle_room_message_reaction(
                a.timeline.target(),
                &a.event_id,
                &a.key,
                a.shortcode.as_deref(),
            )
            .await?;
            CommandOutput::json(&added)
        }),
        "recent_emoji" => {
            Box::pin(async move { CommandOutput::json(&client::recent_emoji().await?) })
        }
        "record_recent_emoji" => Box::pin(async move {
            let a: EmojiListArgs = parse(args)?;
            client::record_recent_emoji(a.emoji).unit()
        }),
        "image_packs" => Box::pin(async move {
            let a: OptionalRoomArgs = parse(args)?;
            CommandOutput::json(&client::image_packs(a.room_id.as_deref()).await?)
        }),
        "send_sticker" => Box::pin(async move {
            let a: SendStickerArgs = parse(args)?;
            client::send_sticker(a.timeline.target(), a.image, a.reply_to_event_id)
                .await
                .unit()
        }),
        "add_image_to_user_pack" => Box::pin(async move {
            let a: AddImageToUserPackArgs = parse(args)?;
            let packs = client::add_image_to_user_pack(a.image, a.room_id.as_deref()).await?;
            CommandOutput::json(&packs)
        }),
        "upload_image_to_user_pack" => Box::pin(async move {
            let a: AddImageToUserPackArgs = parse(args)?;
            let packs =
                client::upload_image_to_user_pack(a.image, payload, a.room_id.as_deref()).await?;
            CommandOutput::json(&packs)
        }),
        "remove_image_from_user_pack" => Box::pin(async move {
            let a: RemoveImageFromUserPackArgs = parse(args)?;
            let packs =
                client::remove_image_from_user_pack(&a.shortcode, a.room_id.as_deref()).await?;
            CommandOutput::json(&packs)
        }),
        "set_image_pack_enabled_globally" => Box::pin(async move {
            let a: SetImagePackEnabledGloballyArgs = parse(args)?;
            let packs = client::set_image_pack_enabled_globally(
                &a.pack_room_id,
                &a.state_key,
                a.enabled,
                a.room_id.as_deref(),
            )
            .await?;
            CommandOutput::json(&packs)
        }),
        "send_poll" => Box::pin(async move {
            let a: SendPollArgs = parse(args)?;
            client::send_room_poll(
                a.timeline.target(),
                a.question,
                a.answers,
                a.hide_results_until_closed,
                a.max_selections,
            )
            .await
            .unit()
        }),
        "edit_poll" => Box::pin(async move {
            let a: EditPollArgs = parse(args)?;
            let outcome = client::edit_room_poll(
                a.timeline.target(),
                &a.poll_event_id,
                a.question,
                a.answers,
                a.hide_results_until_closed,
                a.max_selections,
            )
            .await?;
            CommandOutput::json(&outcome)
        }),
        "end_poll" => Box::pin(async move {
            let a: PollArgs = parse(args)?;
            client::end_room_poll(a.timeline.target(), &a.poll_event_id)
                .await
                .unit()
        }),
        "send_poll_vote" => Box::pin(async move {
            let a: PollVoteArgs = parse(args)?;
            client::send_room_poll_vote(a.timeline.target(), &a.poll_event_id, a.answer_ids)
                .await
                .unit()
        }),

        "discover_rooms" => Box::pin(async move {
            let a: DiscoverRoomsArgs = parse(args)?;
            CommandOutput::json(
                &client::discover_public_rooms(&a.homeserver, &a.query, a.spaces_only).await?,
            )
        }),
        "lookup_room_address" => Box::pin(async move {
            let a: LookupRoomAddressArgs = parse(args)?;
            CommandOutput::json(&client::lookup_room_address(&a.query, &a.via).await?)
        }),
        "knock_discovered_room" => Box::pin(async move {
            let a: KnockRoomArgs = parse(args)?;
            CommandOutput::json(
                &client::knock_discovered_room(
                    &a.room_id_or_alias,
                    &a.via,
                    a.reason,
                    a.join_action,
                )
                .await?,
            )
        }),
        "own_membership" => Box::pin(async move {
            let a: RoomArgs = parse(args)?;
            CommandOutput::json(&client::own_membership(&a.room_id).await?)
        }),
        "retract_knock" => Box::pin(async move {
            let a: RoomArgs = parse(args)?;
            client::retract_knock(&a.room_id).await.unit()
        }),
        "join_discovered_room" => Box::pin(async move {
            let a: JoinRoomArgs = parse(args)?;
            let room_id = client::join_discovered_room(&a.room_id_or_alias, &a.via).await?;
            CommandOutput::json(&room_id)
        }),
        "upgrade_room" => Box::pin(async move {
            let a: RoomArgs = parse(args)?;
            CommandOutput::json(&client::upgrade_room(&a.room_id).await?)
        }),
        "join_successor_room" => Box::pin(async move {
            let a: RoomArgs = parse(args)?;
            CommandOutput::json(&client::join_successor_room(&a.room_id).await?)
        }),
        "room_permalink" => Box::pin(async move {
            let a: RoomArgs = parse(args)?;
            CommandOutput::json(&client::room_permalink(&a.room_id).await?)
        }),
        "search_direct_chat_users" => Box::pin(async move {
            let a: QueryArgs = parse(args)?;
            CommandOutput::json(&client::search_direct_chat_users(&a.query).await?)
        }),
        "lookup_direct_chat_user" => Box::pin(async move {
            let a: QueryArgs = parse(args)?;
            CommandOutput::json(&client::lookup_direct_chat_user(&a.query).await?)
        }),

        "space_list" => {
            Box::pin(async move { CommandOutput::json(&client::current_space_list().await?) })
        }
        "open_space_room_list" => Box::pin(async move {
            let a: SpaceArgs = parse(args)?;
            CommandOutput::json(&client::open_space_room_list(&a.space_id).await?)
        }),
        "paginate_space_room_list" => Box::pin(async move {
            let a: SpaceArgs = parse(args)?;
            client::paginate_space_room_list(&a.space_id).await.unit()
        }),
        "reload_space_room_list" => Box::pin(async move {
            let a: SpaceArgs = parse(args)?;
            client::reload_space_room_list(&a.space_id).await.unit()
        }),
        "close_space_room_list" => Box::pin(async move {
            let a: SpaceArgs = parse(args)?;
            client::close_space_room_list(&a.space_id);
            unit()
        }),
        "join_space_room" => Box::pin(async move {
            let a: JoinSpaceRoomArgs = parse(args)?;
            let outcome = client::join_space_room(&a.room_id, a.via, a.join_action).await?;
            CommandOutput::json(&outcome)
        }),
        "create_space" => Box::pin(async move {
            let a: CreateSpaceArgs = parse(args)?;
            let space_id = client::create_space(
                a.name,
                a.topic,
                a.alias_localpart,
                a.is_public,
                a.avatar_content_type,
                payload,
            )
            .await?;
            CommandOutput::json(&space_id)
        }),
        "add_rooms_to_space" => Box::pin(async move {
            let a: AddRoomsToSpaceArgs = parse(args)?;
            CommandOutput::json(&client::add_rooms_to_space(&a.space_id, a.room_ids).await?)
        }),
        "leave_space_preview" => Box::pin(async move {
            let a: SpaceArgs = parse(args)?;
            CommandOutput::json(&client::leave_space_preview(&a.space_id).await?)
        }),
        "leave_space" => Box::pin(async move {
            let a: LeaveSpaceArgs = parse(args)?;
            client::leave_space(&a.space_id, a.room_ids).await.unit()
        }),

        "account_info" => {
            Box::pin(async move { CommandOutput::json(&client::current_account_info().await) })
        }
        "cached_account_info" => {
            Box::pin(async move { CommandOutput::json(&client::cached_account_info().await) })
        }
        "account_management" => {
            Box::pin(async move { CommandOutput::json(&client::account_management().await?) })
        }
        "sync_state" => Box::pin(async move { CommandOutput::json(&client::current_sync_state()) }),
        "retry_sync_now" => Box::pin(async move {
            client::retry_sync_now();
            unit()
        }),
        "ignored_users" => {
            Box::pin(async move { CommandOutput::json(&client::ignored_users().await?) })
        }
        "user_presence" => Box::pin(async move {
            let a: UserArgs = parse(args)?;
            CommandOutput::json(&client::user_presence(a.user_id).await?)
        }),
        "user_presences" => Box::pin(async move {
            let a: UserPresencesArgs = parse(args)?;
            CommandOutput::json(&client::user_presences(a.user_ids).await?)
        }),
        "set_hide_unknown_events" => Box::pin(async move {
            let a: HideUnknownEventsArgs = parse(args)?;
            client::set_hide_unknown_events(a.hide).await;
            unit()
        }),
        "set_send_read_receipts" => Box::pin(async move {
            let a: SendReadReceiptsArgs = parse(args)?;
            client::set_send_read_receipts(a.send);
            unit()
        }),
        "set_own_presence" => Box::pin(async move {
            let a: SetOwnPresenceArgs = parse(args)?;
            client::set_own_presence(a.presence).await.unit()
        }),
        "set_user_ignored" => Box::pin(async move {
            let a: SetUserIgnoredArgs = parse(args)?;
            client::set_user_ignored(&a.user_id, a.ignored).await.unit()
        }),
        "update_account_profile" => Box::pin(async move {
            let a: UpdateAccountProfileArgs = parse(args)?;
            let avatar = match a.avatar {
                AvatarChangeArgs::Keep => client::AvatarChange::Keep,
                AvatarChangeArgs::Replace { content_type } => client::AvatarChange::Replace {
                    content_type,
                    data: payload,
                },
                AvatarChangeArgs::Remove => client::AvatarChange::Remove,
            };
            let profile = client::update_account_profile(a.display_name, avatar).await?;
            CommandOutput::json(&profile)
        }),
        "change_password" => Box::pin(async move {
            let a: ChangePasswordArgs = parse(args)?;
            client::change_password(a.current_password, a.new_password)
                .await
                .unit()
        }),
        "deactivate_account" => Box::pin(async move {
            let a: DeactivateAccountArgs = parse(args)?;
            client::deactivate_account(a.password).await.unit()
        }),

        "set_pusher" => Box::pin(async move {
            let a: SetPusherArgs = parse(args)?;
            client::set_pusher(client::SetPusherRequest {
                pushkey: a.pushkey,
                app_id: a.app_id,
                gateway_url: a.gateway_url,
                data_message: a.data_message,
                device_display_name: a.device_display_name,
                lang: a.lang,
            })
            .await
            .unit()
        }),
        "delete_pusher" => Box::pin(async move {
            let a: DeletePusherArgs = parse(args)?;
            client::delete_pusher(a.pushkey, a.app_id).await.unit()
        }),

        "list_devices" => {
            Box::pin(async move { CommandOutput::json(&client::list_devices().await?) })
        }
        "rename_device" => Box::pin(async move {
            let a: RenameDeviceArgs = parse(args)?;
            client::rename_device(&a.device_id, &a.display_name)
                .await
                .unit()
        }),
        "delete_device" => Box::pin(async move {
            let a: DeleteDeviceArgs = parse(args)?;
            CommandOutput::json(&client::delete_device(&a.device_id, a.password).await?)
        }),

        "verification_status" => {
            Box::pin(
                async move { CommandOutput::json(&client::refreshed_verification_status().await) },
            )
        }
        "user_verification_status" => Box::pin(async move {
            let a: UserArgs = parse(args)?;
            CommandOutput::json(&client::user_verification_status(a.user_id).await)
        }),
        "room_identity_warnings" => Box::pin(async move {
            let a: RoomArgs = parse(args)?;
            CommandOutput::json(&client::room_identity_warnings(&a.room_id)?)
        }),
        "acknowledge_identity_change" => Box::pin(async move {
            let a: UserArgs = parse(args)?;
            client::acknowledge_identity_change(&a.user_id).await.unit()
        }),
        "recover_with_key" => Box::pin(async move {
            let a: RecoverWithKeyArgs = parse(args)?;
            client::recover_with_key(a.recovery_key).await.unit()
        }),
        "enable_backup" => {
            Box::pin(async move { CommandOutput::json(&client::enable_backup().await?) })
        }
        "reset_backup" => {
            Box::pin(async move { CommandOutput::json(&client::reset_backup().await?) })
        }
        "start_identity_reset" => {
            Box::pin(async move { CommandOutput::json(&client::start_identity_reset().await?) })
        }
        "submit_identity_reset_password" => Box::pin(async move {
            let a: IdentityResetPasswordArgs = parse(args)?;
            CommandOutput::json(&client::submit_identity_reset_password(a.password).await?)
        }),
        "await_identity_reset_approval" => {
            Box::pin(
                async move { CommandOutput::json(&client::await_identity_reset_approval().await?) },
            )
        }
        "retry_identity_reset_approval" => Box::pin(async move {
            client::retry_identity_reset_approval();
            unit()
        }),
        "cancel_identity_reset" => Box::pin(async move {
            client::cancel_identity_reset().await;
            unit()
        }),
        "start_sas_verification" => Box::pin(async move {
            let a: DeviceArgs = parse(args)?;
            CommandOutput::json(&client::start_sas_verification(a.device_id).await?)
        }),
        "start_user_verification" => Box::pin(async move {
            let a: UserArgs = parse(args)?;
            CommandOutput::json(&client::start_user_verification(a.user_id).await?)
        }),
        "accept_sas_verification" => Box::pin(async move {
            let a: VerificationFlowArgs = parse(args)?;
            client::accept_sas_verification(a.user_id, a.flow_id)
                .await
                .unit()
        }),
        "start_sas_comparison" => Box::pin(async move {
            let a: VerificationFlowArgs = parse(args)?;
            client::start_sas_comparison(a.user_id, a.flow_id)
                .await
                .unit()
        }),
        "confirm_sas_verification" => Box::pin(async move {
            let a: VerificationFlowArgs = parse(args)?;
            client::confirm_sas_verification(a.user_id, a.flow_id)
                .await
                .unit()
        }),
        "mismatch_sas_verification" => Box::pin(async move {
            let a: VerificationFlowArgs = parse(args)?;
            client::mismatch_sas_verification(a.user_id, a.flow_id)
                .await
                .unit()
        }),
        "cancel_sas_verification" => Box::pin(async move {
            let a: VerificationFlowArgs = parse(args)?;
            client::cancel_sas_verification(a.user_id, a.flow_id).await;
            unit()
        }),
        "dismiss_sas_verification" => Box::pin(async move {
            let a: VerificationFlowArgs = parse(args)?;
            client::dismiss_sas_verification(a.user_id, a.flow_id).await;
            unit()
        }),

        other => {
            Box::pin(async move { Err(HubError::invalid(format!("Unknown command: {other}"))) })
        }
    }
}

fn parse<T: DeserializeOwned>(args: &str) -> Result<T, HubError> {
    let args = if args.is_empty() { "{}" } else { args };
    serde_json::from_str(args)
        .map_err(|error| HubError::invalid(format!("Invalid command arguments: {error}")))
}

fn non_blank(text: Option<String>) -> Option<String> {
    text.filter(|text| !text.trim().is_empty())
}

fn unit() -> CommandResult {
    Ok(CommandOutput::default())
}

fn flag(success: bool, error: Option<HubError>, fallback: &str) -> CommandResult {
    if success {
        unit()
    } else {
        Err(error.unwrap_or_else(|| HubError::new(ErrorCode::Unknown, fallback)))
    }
}

/// Adapts client results to a [`CommandResult`].
trait ClientResultExt {
    fn unit(self) -> CommandResult;
}

impl ClientResultExt for Result<(), HubError> {
    fn unit(self) -> CommandResult {
        self.and_then(|()| unit())
    }
}

trait ClientBytesExt {
    fn optional_bytes(self) -> CommandResult;
}

impl ClientBytesExt for Result<Option<Vec<u8>>, HubError> {
    fn optional_bytes(self) -> CommandResult {
        self.map(optional_bytes)
    }
}

fn optional_bytes(bytes: Option<Vec<u8>>) -> CommandOutput {
    CommandOutput::bytes(bytes.unwrap_or_default())
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct StorageArgs {
    data_dir: String,
    #[serde(default)]
    hide_unknown_events: bool,
    #[serde(default = "default_true")]
    send_read_receipts: bool,
}

fn default_true() -> bool {
    true
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct HideUnknownEventsArgs {
    hide: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SendReadReceiptsArgs {
    send: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ServerArgs {
    server_name_or_url: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct AccountArgs {
    account_id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct LoginArgs {
    homeserver_url: String,
    username: String,
    password: String,
    expected_user_id: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct OAuthLoginArgs {
    server_name_or_url: String,
    expected_user_id: Option<String>,
    callback_page: BrowserLoginPage,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SsoLoginArgs {
    server_name_or_url: String,
    idp_id: Option<String>,
    expected_user_id: Option<String>,
    callback_page: BrowserLoginPage,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SsoProviderIconArgs {
    homeserver_url: String,
    mxc_uri: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct BrowserLoginAttemptArgs {
    attempt: u64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct OAuthRedirectArgs {
    attempt: u64,
    redirect_url: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RoomArgs {
    room_id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RoomEventAtArgs {
    room_id: String,
    timestamp_ms: u64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RoomMemberProfilesArgs {
    room_id: String,
    user_ids: Vec<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ReportRoomArgs {
    room_id: String,
    reason: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SendTypingNoticeArgs {
    room_id: String,
    typing: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct OptionalRoomArgs {
    room_id: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SpaceArgs {
    space_id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SendStickerArgs {
    #[serde(flatten)]
    timeline: TimelineArgs,
    image: ImagePackImageData,
    reply_to_event_id: Option<String>,
}

/// `room_id` only scopes the pack list returned after the edit.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct AddImageToUserPackArgs {
    image: ImagePackImageData,
    room_id: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct JoinSpaceRoomArgs {
    room_id: String,
    #[serde(default)]
    via: Vec<String>,
    join_action: SpaceJoinActionData,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RemoveImageFromUserPackArgs {
    shortcode: String,
    room_id: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SetImagePackEnabledGloballyArgs {
    pack_room_id: String,
    state_key: String,
    enabled: bool,
    room_id: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct LeaveSpaceArgs {
    space_id: String,
    /// Rooms below the space to leave along with it.
    room_ids: Vec<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct UserArgs {
    user_id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct DeviceArgs {
    device_id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct VerificationFlowArgs {
    user_id: String,
    flow_id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RenameDeviceArgs {
    device_id: String,
    display_name: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct DeleteDeviceArgs {
    device_id: String,
    password: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct QueryArgs {
    query: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RoomUserArgs {
    room_id: String,
    user_id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RoomMemberModerationArgs {
    room_id: String,
    user_id: String,
    reason: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SetRoomMemberPowerLevelArgs {
    room_id: String,
    user_id: String,
    power_level: i64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SetRoomPowerLevelThresholdArgs {
    room_id: String,
    action: PowerLevelActionData,
    power_level: i64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SetMyRoomNicknameArgs {
    room_id: String,
    nickname: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SetRoomNameArgs {
    room_id: String,
    name: String,
}

/// A missing or blank topic removes it.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SetRoomTopicArgs {
    room_id: String,
    topic: Option<String>,
}

/// The image itself comes as the payload.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SetRoomAvatarArgs {
    room_id: String,
    content_type: Option<String>,
}

/// `allowedSpaceIds` only matters for the restricted rules.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SetRoomJoinRuleArgs {
    room_id: String,
    join_rule: JoinRuleData,
    #[serde(default)]
    allowed_space_ids: Vec<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SetRoomHistoryVisibilityArgs {
    room_id: String,
    history_visibility: HistoryVisibilityData,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SetRoomDirectoryVisibilityArgs {
    room_id: String,
    published: bool,
}

/// The address is `#localpart:` the user's own homeserver.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct AddRoomAliasArgs {
    room_id: String,
    localpart: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RoomAliasArgs {
    room_id: String,
    alias: String,
}

/// A missing alias removes the main address.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SetRoomCanonicalAliasArgs {
    room_id: String,
    alias: Option<String>,
}

/// A room's main timeline, or one of its thread timelines when
/// `threadRootEventId` is set; with `focusedEventId` the timeline loaded
/// around that event instead of the live one.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct TimelineArgs {
    room_id: String,
    #[serde(default)]
    thread_root_event_id: Option<String>,
    #[serde(default)]
    focused_event_id: Option<String>,
}

impl TimelineArgs {
    fn target(&self) -> client::TimelineTarget<'_> {
        client::TimelineTarget {
            room_id: &self.room_id,
            thread_root_event_id: self.thread_root_event_id.as_deref(),
            focused_event_id: self.focused_event_id.as_deref(),
        }
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct MarkRoomReadUpToArgs {
    room_id: String,
    event_id: String,
    reached_latest: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct FocusedTimelineArgs {
    room_id: String,
    #[serde(default)]
    thread_root_event_id: Option<String>,
    focused_event_id: String,
}

impl FocusedTimelineArgs {
    fn target(&self) -> client::TimelineTarget<'_> {
        client::TimelineTarget {
            room_id: &self.room_id,
            thread_root_event_id: self.thread_root_event_id.as_deref(),
            focused_event_id: Some(&self.focused_event_id),
        }
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ThreadArgs {
    room_id: String,
    thread_root_event_id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct DraftArgs {
    room_id: String,
    #[serde(default)]
    thread_root_event_id: Option<String>,
    #[serde(default)]
    slot: ComposerDraftSlotData,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SaveDraftArgs {
    #[serde(flatten)]
    location: DraftArgs,
    draft: ComposerDraftData,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RoomEventPreviewArgs {
    room_id: String,
    event_id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct MessageEditHistoryArgs {
    room_id: String,
    event_id: String,
    shown_edit_event_id: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RoomThreadsArgs {
    room_id: String,
    load_more: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RoomEventArgs {
    #[serde(flatten)]
    timeline: TimelineArgs,
    event_id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RoomTransactionArgs {
    #[serde(flatten)]
    timeline: TimelineArgs,
    transaction_id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RoomAvatarArgs {
    room_id: String,
    avatar_url: String,
    width: u32,
    height: u32,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct AccountAvatarArgs {
    avatar_url: String,
    width: u32,
    height: u32,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SetRoomPinnedArgs {
    room_id: String,
    is_pinned: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SetRoomFoldersArgs {
    room_id: String,
    added: Vec<String>,
    removed: Vec<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SaveRoomFolderArgs {
    previous_name: Option<String>,
    name: String,
    added_room_ids: Vec<String>,
    removed_room_ids: Vec<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct InterruptedRoomFolderSaveArgs {
    previous_name: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct DeleteRoomFolderArgs {
    name: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SetRoomFavouriteOrdersArgs {
    orders: Vec<FavouriteOrderData>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SetRoomNotificationModeArgs {
    room_id: String,
    mode: RoomNotificationModeData,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SetRoomMarkedUnreadArgs {
    room_id: String,
    unread: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SetRoomDirectArgs {
    room_id: String,
    is_direct: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct CreateRoomArgs {
    name: String,
    topic: Option<String>,
    room_alias_name: Option<String>,
    invite_user_ids: Vec<String>,
    #[serde(flatten)]
    access: NewRoomAccessData,
    is_encrypted: bool,
    parent_space_id: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct KnockRoomArgs {
    room_id_or_alias: String,
    #[serde(default)]
    via: Vec<String>,
    reason: Option<String>,
    join_action: SpaceJoinActionData,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct KnockRequestArgs {
    room_id: String,
    user_id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct DeclineKnockRequestArgs {
    room_id: String,
    user_id: String,
    reason: Option<String>,
    ban: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct MarkKnockRequestsSeenArgs {
    room_id: String,
    user_ids: Vec<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct CreateSpaceArgs {
    name: String,
    topic: Option<String>,
    alias_localpart: Option<String>,
    is_public: bool,
    avatar_content_type: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct AddRoomsToSpaceArgs {
    space_id: String,
    room_ids: Vec<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct TimelinePageArgs {
    #[serde(flatten)]
    timeline: TimelineArgs,
    limit: u32,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct MessageSearchArgs {
    room_id: String,
    query: String,
    #[serde(default)]
    filter: MessageSearchFilterData,
    anchor_message_id: Option<String>,
    limit: u32,
    search_backwards_limit: u32,
    /// Searches unencrypted rooms on the homeserver; see
    /// `client::search_room_messages`.
    #[serde(default)]
    use_server_search: bool,
    /// Searches the local index of encrypted rooms; see
    /// `client::search_room_messages`.
    #[serde(default)]
    use_local_index: bool,
    /// Continues a server or index search; set, it takes the place of the
    /// anchor.
    server_next_batch: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RoomMediaPageArgs {
    room_id: String,
    anchor_message_id: Option<String>,
    direction: RoomMediaPageDirection,
    limit: u32,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct RoomMediaPage {
    items: Vec<RoomMediaItemData>,
    reached_boundary: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RoomMediaHistoryArgs {
    room_id: String,
    from: Option<String>,
    limit: u32,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct MessageImageArgs {
    room_id: String,
    image_source: String,
    image_thumbnail_source: Option<String>,
    width: u32,
    height: u32,
    #[serde(default)]
    original: bool,
    #[serde(default)]
    animated: bool,
    #[serde(default)]
    refetch: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct MxcImageArgs {
    url: String,
    width: u32,
    height: u32,
    #[serde(default)]
    original: bool,
    #[serde(default)]
    refetch: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct MessageMediaFileReleaseArgs {
    lease: u64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct MessageMediaFileArgs {
    room_id: String,
    media_source: String,
    file_name: Option<String>,
    mime_type: Option<String>,
    declared_size: Option<u64>,
    max_bytes: Option<u64>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct MessageFileDownloadArgs {
    room_id: String,
    file_source: String,
    destination_path: String,
    file_name: String,
    declared_size: Option<u64>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct TransferArgs {
    transfer_id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SendMessageArgs {
    #[serde(flatten)]
    timeline: TimelineArgs,
    body: String,
    formatted_body: Option<String>,
    mentions: Vec<String>,
    reply_to_event_id: Option<String>,
    /// Sends an `m.emote`, which the composer's `/me` asks for.
    #[serde(default)]
    is_emote: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SendImageArgs {
    #[serde(flatten)]
    timeline: TimelineArgs,
    file_name: String,
    mime_type: String,
    /// Absent for images that only exist in memory, which come as the payload.
    source_path: Option<String>,
    width: u32,
    height: u32,
    reply_to_event_id: Option<String>,
    #[serde(default)]
    is_spoiler: bool,
    spoiler_reason: Option<String>,
    caption: Option<String>,
    #[serde(default)]
    send_original: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SendAudioArgs {
    #[serde(flatten)]
    timeline: TimelineArgs,
    file_name: String,
    mime_type: String,
    source_path: String,
    duration_millis: u32,
    reply_to_event_id: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SendFileArgs {
    #[serde(flatten)]
    timeline: TimelineArgs,
    file_name: String,
    mime_type: String,
    source_path: String,
    file_size: u64,
    caption: Option<String>,
    reply_to_event_id: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SendVideoArgs {
    #[serde(flatten)]
    timeline: TimelineArgs,
    file_name: String,
    mime_type: String,
    source_path: String,
    file_size: u64,
    width: u32,
    height: u32,
    duration_millis: Option<u64>,
    thumbnail: Option<VideoThumbnailArgs>,
    caption: Option<String>,
    reply_to_event_id: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct VideoThumbnailArgs {
    path: String,
    mime_type: String,
    width: u32,
    height: u32,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct EditMessageArgs {
    #[serde(flatten)]
    timeline: TimelineArgs,
    event_id: String,
    body: String,
    formatted_body: Option<String>,
    mentions: Vec<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ReportMessageArgs {
    room_id: String,
    event_id: String,
    reason: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ForwardMessagesArgs {
    source_room_id: String,
    source_thread_root_event_id: Option<String>,
    #[serde(default)]
    source_focused_event_id: Option<String>,
    source_event_ids: Vec<String>,
    target_room_ids: Vec<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ToggleReactionArgs {
    #[serde(flatten)]
    timeline: TimelineArgs,
    event_id: String,
    key: String,
    /// Sent along when adding an image reaction (MSC4027).
    #[serde(default)]
    shortcode: Option<String>,
}

#[derive(Deserialize)]
struct EmojiListArgs {
    emoji: Vec<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SendPollArgs {
    #[serde(flatten)]
    timeline: TimelineArgs,
    question: String,
    answers: Vec<String>,
    hide_results_until_closed: bool,
    max_selections: u32,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct EditPollArgs {
    #[serde(flatten)]
    timeline: TimelineArgs,
    poll_event_id: String,
    question: String,
    answers: Vec<String>,
    hide_results_until_closed: bool,
    max_selections: u32,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PollArgs {
    #[serde(flatten)]
    timeline: TimelineArgs,
    poll_event_id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PollVoteArgs {
    #[serde(flatten)]
    timeline: TimelineArgs,
    poll_event_id: String,
    answer_ids: Vec<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct DiscoverRoomsArgs {
    homeserver: String,
    query: String,
    #[serde(default)]
    spaces_only: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct JoinRoomArgs {
    room_id_or_alias: String,
    #[serde(default)]
    via: Vec<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct LookupRoomAddressArgs {
    query: String,
    #[serde(default)]
    via: Vec<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SetUserIgnoredArgs {
    user_id: String,
    ignored: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct UserPresencesArgs {
    user_ids: Vec<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SetOwnPresenceArgs {
    presence: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct UpdateAccountProfileArgs {
    display_name: Option<String>,
    avatar: AvatarChangeArgs,
}

/// The new avatar itself is the command payload.
#[derive(Deserialize)]
#[serde(
    tag = "kind",
    rename_all = "camelCase",
    rename_all_fields = "camelCase"
)]
enum AvatarChangeArgs {
    Keep,
    Replace { content_type: Option<String> },
    Remove,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ChangePasswordArgs {
    current_password: String,
    new_password: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct DeactivateAccountArgs {
    password: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RecoverWithKeyArgs {
    recovery_key: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct IdentityResetPasswordArgs {
    password: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SetPusherArgs {
    pushkey: String,
    app_id: String,
    gateway_url: String,
    data_message: Option<String>,
    device_display_name: Option<String>,
    lang: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct DeletePusherArgs {
    pushkey: String,
    app_id: String,
}

#[cfg(test)]
mod tests {
    use super::{AvatarChangeArgs, UpdateAccountProfileArgs, parse};

    fn avatar_of(args: &str) -> Option<AvatarChangeArgs> {
        parse::<UpdateAccountProfileArgs>(args)
            .ok()
            .map(|args| args.avatar)
    }

    #[test]
    fn a_profile_update_names_one_avatar_change() {
        assert!(matches!(
            avatar_of(r#"{"displayName":"Me","avatar":{"kind":"keep"}}"#),
            Some(AvatarChangeArgs::Keep)
        ));
        assert!(matches!(
            avatar_of(r#"{"avatar":{"kind":"replace","contentType":"image/png"}}"#),
            Some(AvatarChangeArgs::Replace { content_type: Some(content_type) })
                if content_type == "image/png"
        ));
        assert!(matches!(
            avatar_of(r#"{"avatar":{"kind":"remove"}}"#),
            Some(AvatarChangeArgs::Remove)
        ));
        assert!(avatar_of(r#"{"updateAvatar":true,"removeAvatar":true}"#).is_none());
    }
}
