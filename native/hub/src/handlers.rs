use crate::mock_data;
use crate::signals::{
    AccountInfoResponse, ChatMessageSent, ChatMessagesResponse, DirectChatUsersResponse,
    DiscoverRoomsResponse, RequestAccountInfo, RequestChatMessages, RequestDirectChatUsers,
    RequestDiscoverRooms, RequestRoomList, RoomListResponse, SendChatMessage,
};
use rinf::{DartSignal, RustSignal};

pub async fn handle_room_list_requests() {
    let receiver = RequestRoomList::get_dart_signal_receiver();

    while let Some(_) = receiver.recv().await {
        RoomListResponse {
            rooms: mock_data::room_summaries(),
        }
        .send_signal_to_dart();
    }
}

pub async fn handle_chat_messages_requests() {
    let receiver = RequestChatMessages::get_dart_signal_receiver();

    while let Some(signal_pack) = receiver.recv().await {
        let room_id = signal_pack.message.room_id;
        ChatMessagesResponse {
            room_id: room_id.clone(),
            messages: mock_data::room_messages(&room_id),
            current_user_id: mock_data::CURRENT_USER_ID.to_owned(),
            current_user_name: mock_data::CURRENT_USER_NAME.to_owned(),
            typing_users: mock_data::typing_users(&room_id),
        }
        .send_signal_to_dart();
    }
}

pub async fn handle_send_chat_message_requests() {
    let receiver = SendChatMessage::get_dart_signal_receiver();

    while let Some(signal_pack) = receiver.recv().await {
        let room_id = signal_pack.message.room_id;
        let body = signal_pack.message.body;
        ChatMessageSent {
            room_id: room_id.clone(),
            message: mock_data::create_sent_message(&room_id, body),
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
        let response: AccountInfoResponse = mock_data::account_info();
        response.send_signal_to_dart();
    }
}
