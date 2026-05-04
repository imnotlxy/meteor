use crate::client;
use crate::mock_data;
use crate::signals::{
    CancelSasVerificationRequest, ChatMessageSent, ChatMessagesResponse,
    ConfirmSasVerificationRequest, ConfirmSasVerificationResponse, DirectChatUsersResponse,
    DiscoverRoomsResponse, EnableBackupRequest, LoginRequest, LogoutRequest,
    PollSasVerificationRequest, RecoverWithKeyRequest, RequestAccountInfo, RequestChatMessages,
    RequestDirectChatUsers, RequestDiscoverRooms, RequestRoomList, RequestVerificationStatus,
    ResetBackupRequest, RoomListResponse, SendChatMessage, StartSasVerificationRequest,
    StartSasVerificationResponse, StorageConfigRequest,
};
use rinf::{DartSignal, RustSignal};

pub async fn handle_storage_config_requests() {
    let receiver = StorageConfigRequest::get_dart_signal_receiver();

    while let Some(signal_pack) = receiver.recv().await {
        client::configure_app_data_dir(signal_pack.message.data_dir).await;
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

    while let Some(_) = receiver.recv().await {
        let response = client::logout().await;
        response.send_signal_to_dart();
    }
}

pub async fn handle_room_list_requests() {
    let receiver = RequestRoomList::get_dart_signal_receiver();

    while let Some(_) = receiver.recv().await {
        let rooms = client::current_room_list().await;
        RoomListResponse { rooms }.send_signal_to_dart();
    }
}

pub async fn handle_chat_messages_requests() {
    let receiver = RequestChatMessages::get_dart_signal_receiver();

    while let Some(signal_pack) = receiver.recv().await {
        let room_id = signal_pack.message.room_id;
        let messages = client::get_room_messages(&room_id).await;
        let account_info = client::current_account_info().await;
        let current_user_id = account_info
            .as_ref()
            .map(|info| info.matrix_id.clone())
            .unwrap_or_default();
        let current_user_name = account_info
            .map(|info| info.display_name)
            .unwrap_or_else(|| current_user_id.clone());
        ChatMessagesResponse {
            room_id: room_id.clone(),
            messages,
            current_user_id,
            current_user_name,
            typing_users: Vec::new(),
        }
        .send_signal_to_dart();
    }
}

pub async fn handle_send_chat_message_requests() {
    let receiver = SendChatMessage::get_dart_signal_receiver();

    while let Some(signal_pack) = receiver.recv().await {
        let room_id = signal_pack.message.room_id;
        let body = signal_pack.message.body;
        if let Some(message) = client::send_room_message(&room_id, body).await {
            ChatMessageSent {
                room_id: room_id.clone(),
                message,
            }
            .send_signal_to_dart();
        }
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
            rooms: mock_data::discover_rooms(&homeserver, &query),
        }
        .send_signal_to_dart();
    }
}

pub async fn handle_direct_chat_users_requests() {
    let receiver = RequestDirectChatUsers::get_dart_signal_receiver();

    while let Some(signal_pack) = receiver.recv().await {
        let query = signal_pack.message.query;
        let (users, is_search_result) = mock_data::direct_chat_users(&query);
        DirectChatUsersResponse {
            query,
            users,
            is_search_result,
        }
        .send_signal_to_dart();
    }
}

pub async fn handle_account_info_requests() {
    let receiver = RequestAccountInfo::get_dart_signal_receiver();

    while let Some(_) = receiver.recv().await {
        let response = if let Some(info) = client::current_account_info().await {
            info
        } else {
            mock_data::account_info()
        };
        response.send_signal_to_dart();
    }
}

pub async fn handle_verification_status_requests() {
    let receiver = RequestVerificationStatus::get_dart_signal_receiver();

    while let Some(_) = receiver.recv().await {
        client::current_verification_status()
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

    while let Some(_) = receiver.recv().await {
        client::enable_backup().await.send_signal_to_dart();
    }
}

pub async fn handle_reset_backup_requests() {
    let receiver = ResetBackupRequest::get_dart_signal_receiver();

    while let Some(_) = receiver.recv().await {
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

pub async fn handle_poll_sas_verification_requests() {
    let receiver = PollSasVerificationRequest::get_dart_signal_receiver();

    while let Some(_) = receiver.recv().await {
        client::poll_sas_verification().await;
    }
}

pub async fn handle_confirm_sas_verification_requests() {
    let receiver = ConfirmSasVerificationRequest::get_dart_signal_receiver();

    while let Some(_) = receiver.recv().await {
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

    while let Some(_) = receiver.recv().await {
        client::cancel_sas_verification().await;
    }
}
