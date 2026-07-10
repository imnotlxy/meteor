use crate::client;
use crate::signals::{
    AcceptRoomInviteRequest, AcceptRoomInviteResponse, AcceptSasVerificationRequest,
    AcceptSasVerificationResponse, AccountAvatarResponse, CancelSasVerificationRequest,
    ChatMessagesResponse, ConfirmSasVerificationRequest, ConfirmSasVerificationResponse,
    CreateDirectChatRequest, CreateDirectChatResponse, CreateRoomRequest, CreateRoomResponse,
    DeleteChatMessage, DeleteChatMessageResponse, DirectChatUsersResponse, DiscoverRoomsResponse,
    EditChatMessage, EditChatMessageResponse, EnableBackupRequest, EndPollRequest, EndPollResponse,
    ForwardChatMessage, ForwardChatMessageResponse, IgnoredUsersResponse, InviteUserToRoomRequest,
    InviteUserToRoomResponse, JoinDiscoveredRoomRequest, JoinDiscoveredRoomResponse,
    LeaveRoomRequest, LeaveRoomResponse, LoadPreviousMessagesRequest, LoadPreviousMessagesResponse,
    LoginRequest, LogoutRequest, MarkRoomAsRead, MessageAudioResponse, MessageFileResponse,
    MessageImageResponse, MessageSearchResponse, OAuthAbortLoginRequest, OAuthLoginRequest,
    OAuthRedirectRequest, PollSasVerificationRequest, ProbeLoginTypesRequest,
    RecoverWithKeyRequest, RejectRoomInviteRequest, RejectRoomInviteResponse, ReportChatMessage,
    ReportChatMessageResponse, RequestAccountAvatar, RequestAccountInfo, RequestChatMessages,
    RequestDirectChatUsers, RequestDiscoverRooms, RequestIgnoredUsers, RequestMessageAudio,
    RequestMessageFile, RequestMessageImage, RequestMessageSearch, RequestRoomAvatar,
    RequestRoomList, RequestRoomMediaPage, RequestRoomMembers, RequestUserVerificationStatus,
    RequestVerificationStatus, ResetBackupRequest, RoomAvatarResponse, RoomListResponse,
    RoomMediaPageResponse, RoomMembersResponse, SendChatAudio, SendChatFile, SendChatFileResponse,
    SendChatImage, SendChatMessage, SendPollRequest, SendPollResponse, SendPollVoteRequest,
    SendPollVoteResponse, SetRoomPinnedRequest, SetRoomPinnedResponse, SetUserIgnoredRequest,
    SetUserIgnoredResponse, StartSasVerificationRequest, StartSasVerificationResponse,
    StartUserVerificationRequest, StartUserVerificationResponse, StorageConfigRequest,
    ToggleMessageReaction, ToggleMessageReactionResponse, UpdateAccountProfileRequest,
};
use rinf::{DartSignal, DartSignalBinary, RustSignal, RustSignalBinary};

pub async fn handle_storage_config_requests() {
    let receiver = StorageConfigRequest::get_dart_signal_receiver();

    while let Some(signal_pack) = receiver.recv().await {
        client::configure_app_data_dir(signal_pack.message.data_dir).await;
    }
}

pub async fn handle_probe_login_types_requests() {
    let receiver = ProbeLoginTypesRequest::get_dart_signal_receiver();

    while let Some(signal_pack) = receiver.recv().await {
        let response = client::probe_login_types(signal_pack.message.server_name_or_url).await;
        response.send_signal_to_dart();
    }
}

pub async fn handle_login_requests() {
    let receiver = LoginRequest::get_dart_signal_receiver();

    while let Some(signal_pack) = receiver.recv().await {
        let msg = signal_pack.message;
        let response = client::login(msg.homeserver_url, msg.username, msg.password).await;
        response.send_signal_to_dart();
    }
}

pub async fn handle_logout_requests() {
    let receiver = LogoutRequest::get_dart_signal_receiver();

    while receiver.recv().await.is_some() {
        let response = client::logout().await;
        response.send_signal_to_dart();
    }
}

pub async fn handle_oauth_login_requests() {
    let receiver = OAuthLoginRequest::get_dart_signal_receiver();

    while let Some(signal_pack) = receiver.recv().await {
        let response = client::oauth_login(signal_pack.message.server_name_or_url).await;
        response.send_signal_to_dart();
    }
}

pub async fn handle_oauth_abort_login_requests() {
    let receiver = OAuthAbortLoginRequest::get_dart_signal_receiver();

    while receiver.recv().await.is_some() {
        client::oauth_abort_login().await;
    }
}

pub async fn handle_oauth_redirect_requests() {
    let receiver = OAuthRedirectRequest::get_dart_signal_receiver();

    while let Some(signal_pack) = receiver.recv().await {
        client::oauth_complete_from_redirect(signal_pack.message.redirect_url).await;
    }
}

pub async fn handle_room_list_requests() {
    let receiver = RequestRoomList::get_dart_signal_receiver();

    while receiver.recv().await.is_some() {
        let rooms = client::current_room_list().await;
        RoomListResponse { rooms }.send_signal_to_dart();
    }
}

pub async fn handle_room_avatar_requests() {
    let receiver = RequestRoomAvatar::get_dart_signal_receiver();

    while let Some(signal_pack) = receiver.recv().await {
        let request = signal_pack.message;
        let response = match client::get_room_avatar(
            &request.room_id,
            &request.avatar_url,
            request.width,
            request.height,
        )
        .await
        {
            Ok(bytes) => RoomAvatarResponse {
                room_id: request.room_id,
                avatar_url: request.avatar_url,
                success: true,
                bytes,
                error: None,
            },
            Err(error) => RoomAvatarResponse {
                room_id: request.room_id,
                avatar_url: request.avatar_url,
                success: false,
                bytes: None,
                error: Some(error),
            },
        };
        response.send_signal_to_dart();
    }
}

pub async fn handle_message_image_requests() {
    let receiver = RequestMessageImage::get_dart_signal_receiver();

    while let Some(signal_pack) = receiver.recv().await {
        let request = signal_pack.message;
        let response = match client::get_message_image(
            &request.room_id,
            &request.image_source,
            request.image_thumbnail_source.as_deref(),
            request.width,
            request.height,
        )
        .await
        {
            Ok(bytes) => {
                MessageImageResponse {
                    room_id: request.room_id,
                    image_source: request.image_source,
                    success: true,
                    error: None,
                }
                .send_signal_to_dart(bytes.unwrap_or_default());
                continue;
            }
            Err(error) => MessageImageResponse {
                room_id: request.room_id,
                image_source: request.image_source,
                success: false,
                error: Some(error),
            },
        };
        response.send_signal_to_dart(Vec::new());
    }
}

pub async fn handle_message_file_requests() {
    let receiver = RequestMessageFile::get_dart_signal_receiver();

    while let Some(signal_pack) = receiver.recv().await {
        let request = signal_pack.message;
        tokio::spawn(async move {
            let result = client::save_message_file(
                &request.room_id,
                &request.file_source,
                &request.destination_path,
                request.file_name,
                &request.mime_type,
            )
            .await;
            MessageFileResponse {
                room_id: request.room_id,
                request_id: request.request_id,
                file_source: request.file_source,
                destination_path: request.destination_path,
                success: result.is_ok(),
                error: result.err(),
            }
            .send_signal_to_dart();
        });
    }
}

pub async fn handle_message_audio_requests() {
    let receiver = RequestMessageAudio::get_dart_signal_receiver();

    while let Some(signal_pack) = receiver.recv().await {
        let request = signal_pack.message;
        tokio::spawn(async move {
            let response =
                match client::get_message_audio(&request.room_id, &request.audio_source).await {
                    Ok(bytes) => {
                        MessageAudioResponse {
                            room_id: request.room_id,
                            audio_source: request.audio_source,
                            success: true,
                            error: None,
                        }
                        .send_signal_to_dart(bytes.unwrap_or_default());
                        return;
                    }
                    Err(error) => MessageAudioResponse {
                        room_id: request.room_id,
                        audio_source: request.audio_source,
                        success: false,
                        error: Some(error),
                    },
                };
            response.send_signal_to_dart(Vec::new());
        });
    }
}

pub async fn handle_accept_room_invite_requests() {
    let receiver = AcceptRoomInviteRequest::get_dart_signal_receiver();

    while let Some(signal_pack) = receiver.recv().await {
        let room_id = signal_pack.message.room_id;
        let response = match client::accept_room_invite(&room_id).await {
            Ok(()) => AcceptRoomInviteResponse {
                room_id,
                success: true,
                error: None,
            },
            Err(error) => AcceptRoomInviteResponse {
                room_id,
                success: false,
                error: Some(error),
            },
        };
        response.send_signal_to_dart();
    }
}

pub async fn handle_reject_room_invite_requests() {
    let receiver = RejectRoomInviteRequest::get_dart_signal_receiver();

    while let Some(signal_pack) = receiver.recv().await {
        let room_id = signal_pack.message.room_id;
        let response = match client::reject_room_invite(&room_id).await {
            Ok(()) => RejectRoomInviteResponse {
                room_id,
                success: true,
                error: None,
            },
            Err(error) => RejectRoomInviteResponse {
                room_id,
                success: false,
                error: Some(error),
            },
        };
        response.send_signal_to_dart();
    }
}

pub async fn handle_leave_room_requests() {
    let receiver = LeaveRoomRequest::get_dart_signal_receiver();

    while let Some(signal_pack) = receiver.recv().await {
        let room_id = signal_pack.message.room_id;
        let response = match client::leave_joined_room(&room_id).await {
            Ok(()) => LeaveRoomResponse {
                room_id,
                success: true,
                error: None,
            },
            Err(error) => LeaveRoomResponse {
                room_id,
                success: false,
                error: Some(error),
            },
        };
        response.send_signal_to_dart();
    }
}

pub async fn handle_set_room_pinned_requests() {
    let receiver = SetRoomPinnedRequest::get_dart_signal_receiver();

    while let Some(signal_pack) = receiver.recv().await {
        let request = signal_pack.message;
        let response = match client::set_room_pinned(&request.room_id, request.is_pinned).await {
            Ok(()) => SetRoomPinnedResponse {
                room_id: request.room_id,
                is_pinned: request.is_pinned,
                success: true,
                error: None,
            },
            Err(error) => SetRoomPinnedResponse {
                room_id: request.room_id,
                is_pinned: request.is_pinned,
                success: false,
                error: Some(error),
            },
        };
        response.send_signal_to_dart();
    }
}

pub async fn handle_create_room_requests() {
    let receiver = CreateRoomRequest::get_dart_signal_receiver();

    while let Some(signal_pack) = receiver.recv().await {
        let request = signal_pack.message;
        let response = match client::create_group_room(
            request.name,
            request.topic,
            request.room_alias_name,
            request.invite_user_ids,
            request.is_public,
            request.is_encrypted,
        )
        .await
        {
            Ok(room_id) => CreateRoomResponse {
                success: true,
                room_id: Some(room_id),
                error: None,
            },
            Err(error) => CreateRoomResponse {
                success: false,
                room_id: None,
                error: Some(error),
            },
        };
        response.send_signal_to_dart();
    }
}

pub async fn handle_create_direct_chat_requests() {
    let receiver = CreateDirectChatRequest::get_dart_signal_receiver();

    while let Some(signal_pack) = receiver.recv().await {
        let user_id = signal_pack.message.user_id;
        let response = match client::create_direct_chat(user_id.clone()).await {
            Ok(room_id) => CreateDirectChatResponse {
                user_id,
                success: true,
                room_id: Some(room_id),
                error: None,
            },
            Err(error) => CreateDirectChatResponse {
                user_id,
                success: false,
                room_id: None,
                error: Some(error),
            },
        };
        response.send_signal_to_dart();
    }
}

pub async fn handle_invite_user_to_room_requests() {
    let receiver = InviteUserToRoomRequest::get_dart_signal_receiver();

    while let Some(signal_pack) = receiver.recv().await {
        let request = signal_pack.message;
        let response = match client::invite_user_to_room(&request.room_id, &request.user_id).await {
            Ok(()) => InviteUserToRoomResponse {
                room_id: request.room_id,
                user_id: request.user_id,
                success: true,
                error: None,
            },
            Err(error) => InviteUserToRoomResponse {
                room_id: request.room_id,
                user_id: request.user_id,
                success: false,
                error: Some(error),
            },
        };
        response.send_signal_to_dart();
    }
}

pub async fn handle_room_members_requests() {
    let receiver = RequestRoomMembers::get_dart_signal_receiver();

    while let Some(signal_pack) = receiver.recv().await {
        let room_id = signal_pack.message.room_id;
        let response = match client::get_room_members(&room_id).await {
            Ok(members) => RoomMembersResponse {
                room_id,
                members,
                success: true,
                error: None,
            },
            Err(error) => RoomMembersResponse {
                room_id,
                members: Vec::new(),
                success: false,
                error: Some(error),
            },
        };
        response.send_signal_to_dart();
    }
}

pub async fn handle_chat_messages_requests() {
    let receiver = RequestChatMessages::get_dart_signal_receiver();

    while let Some(signal_pack) = receiver.recv().await {
        let room_id = signal_pack.message.room_id;
        let messages = client::get_room_messages(&room_id).await;
        ChatMessagesResponse {
            room_id: room_id.clone(),
            messages,
            current_user_id: String::new(),
            current_user_name: String::new(),
            typing_users: Vec::new(),
        }
        .send_signal_to_dart();

        client::mark_room_as_read(&room_id).await;
    }
}

pub async fn handle_mark_room_as_read_requests() {
    let receiver = MarkRoomAsRead::get_dart_signal_receiver();

    while let Some(signal_pack) = receiver.recv().await {
        client::mark_room_as_read(&signal_pack.message.room_id).await;
    }
}

pub async fn handle_load_previous_messages_requests() {
    let receiver = LoadPreviousMessagesRequest::get_dart_signal_receiver();

    while let Some(signal_pack) = receiver.recv().await {
        let request = signal_pack.message;
        let response =
            match client::load_previous_room_messages(&request.room_id, request.limit).await {
                Ok(reached_start) => LoadPreviousMessagesResponse {
                    room_id: request.room_id,
                    success: true,
                    reached_start,
                    error: None,
                },
                Err(error) => LoadPreviousMessagesResponse {
                    room_id: request.room_id,
                    success: false,
                    reached_start: false,
                    error: Some(error),
                },
            };
        response.send_signal_to_dart();
    }
}

pub async fn handle_message_search_requests() {
    let receiver = RequestMessageSearch::get_dart_signal_receiver();

    while let Some(signal_pack) = receiver.recv().await {
        let request = signal_pack.message;
        let response = match client::search_room_messages(
            &request.room_id,
            &request.query,
            request.anchor_message_id.as_deref(),
            request.limit,
            request.search_backwards_limit,
        )
        .await
        {
            Ok((messages, reached_start)) => MessageSearchResponse {
                room_id: request.room_id,
                query: request.query,
                request_id: request.request_id,
                anchor_message_id: request.anchor_message_id,
                messages,
                reached_start,
                success: true,
                error: None,
            },
            Err(error) => MessageSearchResponse {
                room_id: request.room_id,
                query: request.query,
                request_id: request.request_id,
                anchor_message_id: request.anchor_message_id,
                messages: Vec::new(),
                reached_start: false,
                success: false,
                error: Some(error),
            },
        };
        response.send_signal_to_dart();
    }
}

pub async fn handle_room_media_page_requests() {
    let receiver = RequestRoomMediaPage::get_dart_signal_receiver();

    while let Some(signal_pack) = receiver.recv().await {
        let request = signal_pack.message;
        let direction = request.direction;
        let response = match client::load_room_media_page(
            &request.room_id,
            request.anchor_message_id.as_deref(),
            direction,
            request.limit,
        )
        .await
        {
            Ok(page) => RoomMediaPageResponse {
                room_id: request.room_id,
                direction,
                items: page.items,
                reached_boundary: page.reached_boundary,
                success: true,
                error: None,
            },
            Err(error) => RoomMediaPageResponse {
                room_id: request.room_id,
                direction,
                items: Vec::new(),
                reached_boundary: false,
                success: false,
                error: Some(error),
            },
        };
        response.send_signal_to_dart();
    }
}

pub async fn handle_send_chat_message_requests() {
    let receiver = SendChatMessage::get_dart_signal_receiver();

    while let Some(signal_pack) = receiver.recv().await {
        let request = signal_pack.message;
        client::send_room_message(
            &request.room_id,
            request.body,
            request.formatted_body,
            request.mentions,
            request.reply_to_event_id,
        )
        .await;
    }
}

pub async fn handle_send_chat_image_requests() {
    let receiver = SendChatImage::get_dart_signal_receiver();

    while let Some(signal_pack) = receiver.recv().await {
        let request = signal_pack.message;
        client::send_room_image(
            &request.room_id,
            request.file_name,
            request.mime_type,
            request.bytes,
            request.width,
            request.height,
            request.reply_to_event_id,
        )
        .await;
    }
}

pub async fn handle_send_chat_file_requests() {
    let receiver = SendChatFile::get_dart_signal_receiver();

    while let Some(signal_pack) = receiver.recv().await {
        let request = signal_pack.message;
        tokio::spawn(async move {
            let result = client::send_room_file(
                &request.room_id,
                request.file_name,
                request.mime_type,
                request.source_path,
                request.file_size,
                request.reply_to_event_id,
            )
            .await;
            SendChatFileResponse {
                room_id: request.room_id,
                request_id: request.request_id,
                success: result.is_ok(),
                error: result.err(),
            }
            .send_signal_to_dart();
        });
    }
}

pub async fn handle_send_chat_audio_requests() {
    let receiver = SendChatAudio::get_dart_signal_receiver();

    while let Some(signal_pack) = receiver.recv().await {
        let request = signal_pack.message;
        client::send_room_audio(
            &request.room_id,
            request.file_name,
            request.mime_type,
            request.bytes,
            request.duration_millis,
            request.reply_to_event_id,
        )
        .await;
    }
}

pub async fn handle_edit_chat_message_requests() {
    let receiver = EditChatMessage::get_dart_signal_receiver();

    while let Some(signal_pack) = receiver.recv().await {
        let request = signal_pack.message;
        let result = client::edit_room_message(
            &request.room_id,
            &request.event_id,
            request.body,
            request.formatted_body,
            request.mentions,
        )
        .await;
        EditChatMessageResponse {
            room_id: request.room_id,
            event_id: request.event_id,
            success: result.is_ok(),
            error: result.err(),
        }
        .send_signal_to_dart();
    }
}

pub async fn handle_delete_chat_message_requests() {
    let receiver = DeleteChatMessage::get_dart_signal_receiver();

    while let Some(signal_pack) = receiver.recv().await {
        let request = signal_pack.message;
        let result = client::delete_room_message(&request.room_id, &request.event_id).await;
        DeleteChatMessageResponse {
            room_id: request.room_id,
            event_id: request.event_id,
            success: result.is_ok(),
            error: result.err(),
        }
        .send_signal_to_dart();
    }
}

pub async fn handle_report_chat_message_requests() {
    let receiver = ReportChatMessage::get_dart_signal_receiver();

    while let Some(signal_pack) = receiver.recv().await {
        let request = signal_pack.message;
        let result =
            client::report_room_message(&request.room_id, &request.event_id, request.reason).await;
        ReportChatMessageResponse {
            room_id: request.room_id,
            event_id: request.event_id,
            success: result.is_ok(),
            error: result.err(),
        }
        .send_signal_to_dart();
    }
}

pub async fn handle_forward_chat_message_requests() {
    let receiver = ForwardChatMessage::get_dart_signal_receiver();

    while let Some(signal_pack) = receiver.recv().await {
        let request = signal_pack.message;
        let result = client::forward_room_message(
            &request.source_room_id,
            &request.source_event_id,
            &request.target_room_id,
        )
        .await;
        ForwardChatMessageResponse {
            source_room_id: request.source_room_id,
            source_event_id: request.source_event_id,
            target_room_id: request.target_room_id,
            success: result.is_ok(),
            error: result.err(),
        }
        .send_signal_to_dart();
    }
}

pub async fn handle_toggle_message_reaction_requests() {
    let receiver = ToggleMessageReaction::get_dart_signal_receiver();

    while let Some(signal_pack) = receiver.recv().await {
        let request = signal_pack.message;
        let result =
            client::toggle_room_message_reaction(&request.room_id, &request.event_id, &request.key)
                .await;
        let (success, added, error) = match result {
            Ok(added) => (true, added, None),
            Err(error) => (false, false, Some(error)),
        };
        ToggleMessageReactionResponse {
            room_id: request.room_id,
            event_id: request.event_id,
            key: request.key,
            added,
            success,
            error,
        }
        .send_signal_to_dart();
    }
}

pub async fn handle_send_poll_requests() {
    let receiver = SendPollRequest::get_dart_signal_receiver();

    while let Some(signal_pack) = receiver.recv().await {
        let request = signal_pack.message;
        let result = client::send_room_poll(
            &request.room_id,
            request.question,
            request.answers,
            request.hide_results_until_closed,
        )
        .await;
        SendPollResponse {
            room_id: request.room_id,
            success: result.is_ok(),
            error: result.err(),
        }
        .send_signal_to_dart();
    }
}

pub async fn handle_end_poll_requests() {
    let receiver = EndPollRequest::get_dart_signal_receiver();

    while let Some(signal_pack) = receiver.recv().await {
        let request = signal_pack.message;
        let result = client::end_room_poll(&request.room_id, &request.poll_event_id).await;
        EndPollResponse {
            room_id: request.room_id,
            poll_event_id: request.poll_event_id,
            success: result.is_ok(),
            error: result.err(),
        }
        .send_signal_to_dart();
    }
}

pub async fn handle_send_poll_vote_requests() {
    let receiver = SendPollVoteRequest::get_dart_signal_receiver();

    while let Some(signal_pack) = receiver.recv().await {
        let request = signal_pack.message;
        let result = client::send_room_poll_vote(
            &request.room_id,
            &request.poll_event_id,
            request.answer_id.clone(),
        )
        .await;
        SendPollVoteResponse {
            room_id: request.room_id,
            poll_event_id: request.poll_event_id,
            answer_id: request.answer_id,
            success: result.is_ok(),
            error: result.err(),
        }
        .send_signal_to_dart();
    }
}

pub async fn handle_discover_rooms_requests() {
    let receiver = RequestDiscoverRooms::get_dart_signal_receiver();

    while let Some(signal_pack) = receiver.recv().await {
        let homeserver = signal_pack.message.homeserver;
        let query = signal_pack.message.query;
        DiscoverRoomsResponse {
            homeserver: homeserver.clone(),
            query: query.clone(),
            rooms: client::discover_public_rooms(&homeserver, &query).await,
        }
        .send_signal_to_dart();
    }
}

pub async fn handle_join_discovered_room_requests() {
    let receiver = JoinDiscoveredRoomRequest::get_dart_signal_receiver();

    while let Some(signal_pack) = receiver.recv().await {
        let room_id_or_alias = signal_pack.message.room_id_or_alias;
        let response = match client::join_discovered_room(&room_id_or_alias).await {
            Ok(room_id) => JoinDiscoveredRoomResponse {
                room_id_or_alias,
                room_id: Some(room_id),
                success: true,
                error: None,
            },
            Err(error) => JoinDiscoveredRoomResponse {
                room_id_or_alias,
                room_id: None,
                success: false,
                error: Some(error),
            },
        };
        response.send_signal_to_dart();
    }
}

pub async fn handle_direct_chat_users_requests() {
    let receiver = RequestDirectChatUsers::get_dart_signal_receiver();

    while let Some(signal_pack) = receiver.recv().await {
        let query = signal_pack.message.query;
        let users = client::search_direct_chat_users(&query).await;
        DirectChatUsersResponse {
            query,
            users,
            is_search_result: true,
        }
        .send_signal_to_dart();
    }
}

pub async fn handle_account_info_requests() {
    let receiver = RequestAccountInfo::get_dart_signal_receiver();

    while receiver.recv().await.is_some() {
        let response =
            client::current_account_info()
                .await
                .unwrap_or(crate::signals::AccountInfoResponse {
                    matrix_id: None,
                    display_name: None,
                    avatar_url: None,
                });
        response.send_signal_to_dart();
    }
}

pub async fn handle_ignored_users_requests() {
    let receiver = RequestIgnoredUsers::get_dart_signal_receiver();

    while receiver.recv().await.is_some() {
        let response = match client::ignored_users().await {
            Ok(user_ids) => IgnoredUsersResponse {
                user_ids,
                success: true,
                error: None,
            },
            Err(error) => IgnoredUsersResponse {
                user_ids: Vec::new(),
                success: false,
                error: Some(error),
            },
        };
        response.send_signal_to_dart();
    }
}

pub async fn handle_set_user_ignored_requests() {
    let receiver = SetUserIgnoredRequest::get_dart_signal_receiver();

    while let Some(signal_pack) = receiver.recv().await {
        let request = signal_pack.message;
        let result = client::set_user_ignored(&request.user_id, request.ignored).await;
        SetUserIgnoredResponse {
            user_id: request.user_id,
            ignored: request.ignored,
            success: result.is_ok(),
            error: result.err(),
        }
        .send_signal_to_dart();
    }
}

pub async fn handle_account_avatar_requests() {
    let receiver = RequestAccountAvatar::get_dart_signal_receiver();

    while let Some(signal_pack) = receiver.recv().await {
        let request = signal_pack.message;
        let response =
            match client::get_account_avatar(&request.avatar_url, request.width, request.height)
                .await
            {
                Ok(bytes) => AccountAvatarResponse {
                    avatar_url: request.avatar_url,
                    success: true,
                    bytes,
                    error: None,
                },
                Err(error) => AccountAvatarResponse {
                    avatar_url: request.avatar_url,
                    success: false,
                    bytes: None,
                    error: Some(error),
                },
            };
        response.send_signal_to_dart();
    }
}

pub async fn handle_update_account_profile_requests() {
    let receiver = UpdateAccountProfileRequest::get_dart_signal_receiver();

    while let Some(signal_pack) = receiver.recv().await {
        let request = signal_pack.message;
        client::update_account_profile(
            request.display_name,
            request.update_avatar,
            request.avatar_content_type,
            signal_pack.binary,
        )
        .await
        .send_signal_to_dart();
    }
}

pub async fn handle_verification_status_requests() {
    let receiver = RequestVerificationStatus::get_dart_signal_receiver();

    while receiver.recv().await.is_some() {
        client::current_verification_status()
            .await
            .send_signal_to_dart();
    }
}

pub async fn handle_user_verification_status_requests() {
    let receiver = RequestUserVerificationStatus::get_dart_signal_receiver();

    while let Some(signal_pack) = receiver.recv().await {
        client::user_verification_status(signal_pack.message.user_id)
            .await
            .send_signal_to_dart();
    }
}

pub async fn handle_recover_with_key_requests() {
    let receiver = RecoverWithKeyRequest::get_dart_signal_receiver();

    while let Some(signal_pack) = receiver.recv().await {
        let response = client::recover_with_key(signal_pack.message.recovery_key).await;
        response.send_signal_to_dart();
    }
}

pub async fn handle_enable_backup_requests() {
    let receiver = EnableBackupRequest::get_dart_signal_receiver();

    while receiver.recv().await.is_some() {
        client::enable_backup().await.send_signal_to_dart();
    }
}

pub async fn handle_reset_backup_requests() {
    let receiver = ResetBackupRequest::get_dart_signal_receiver();

    while receiver.recv().await.is_some() {
        client::reset_backup().await.send_signal_to_dart();
    }
}

pub async fn handle_start_sas_verification_requests() {
    let receiver = StartSasVerificationRequest::get_dart_signal_receiver();

    while let Some(signal_pack) = receiver.recv().await {
        let response = match client::start_sas_verification(signal_pack.message.device_id).await {
            Ok(()) => StartSasVerificationResponse {
                success: true,
                error: None,
            },
            Err(error) => StartSasVerificationResponse {
                success: false,
                error: Some(error),
            },
        };
        response.send_signal_to_dart();
    }
}

pub async fn handle_start_user_verification_requests() {
    let receiver = StartUserVerificationRequest::get_dart_signal_receiver();

    while let Some(signal_pack) = receiver.recv().await {
        let user_id = signal_pack.message.user_id;
        let response = match client::start_user_verification(user_id.clone()).await {
            Ok(()) => StartUserVerificationResponse {
                user_id,
                success: true,
                error: None,
            },
            Err(error) => StartUserVerificationResponse {
                user_id,
                success: false,
                error: Some(error),
            },
        };
        response.send_signal_to_dart();
    }
}

pub async fn handle_accept_sas_verification_requests() {
    let receiver = AcceptSasVerificationRequest::get_dart_signal_receiver();

    while receiver.recv().await.is_some() {
        let response = match client::accept_pending_sas_verification().await {
            Ok(()) => AcceptSasVerificationResponse {
                success: true,
                error: None,
            },
            Err(error) => AcceptSasVerificationResponse {
                success: false,
                error: Some(error),
            },
        };
        response.send_signal_to_dart();
    }
}

pub async fn handle_poll_sas_verification_requests() {
    let receiver = PollSasVerificationRequest::get_dart_signal_receiver();

    while receiver.recv().await.is_some() {
        client::poll_sas_verification().await;
    }
}

pub async fn handle_confirm_sas_verification_requests() {
    let receiver = ConfirmSasVerificationRequest::get_dart_signal_receiver();

    while receiver.recv().await.is_some() {
        let response = match client::confirm_sas_verification().await {
            Ok(()) => ConfirmSasVerificationResponse {
                success: true,
                error: None,
            },
            Err(error) => ConfirmSasVerificationResponse {
                success: false,
                error: Some(error),
            },
        };
        response.send_signal_to_dart();
    }
}

pub async fn handle_cancel_sas_verification_requests() {
    let receiver = CancelSasVerificationRequest::get_dart_signal_receiver();

    while receiver.recv().await.is_some() {
        client::cancel_sas_verification().await;
    }
}
