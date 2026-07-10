use super::{DartSignal, Deserialize, RustSignal, Serialize, SignalPiece};

#[derive(Deserialize, DartSignal)]
pub struct RequestDiscoverRooms {
    pub homeserver: String,
    pub query: String,
}

#[derive(Deserialize, DartSignal)]
pub struct JoinDiscoveredRoomRequest {
    pub room_id_or_alias: String,
}

#[derive(Serialize, RustSignal)]
pub struct DiscoverRoomsResponse {
    pub homeserver: String,
    pub query: String,
    pub rooms: Vec<DiscoverRoomData>,
}

#[derive(Serialize, RustSignal)]
pub struct JoinDiscoveredRoomResponse {
    pub room_id_or_alias: String,
    pub room_id: Option<String>,
    pub success: bool,
    pub error: Option<String>,
}

#[derive(Serialize, SignalPiece)]
pub struct DiscoverRoomData {
    pub room_id: String,
    pub name: String,
    pub alias: String,
    pub avatar_url: Option<String>,
}
