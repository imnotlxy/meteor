use super::*;

#[derive(Deserialize, DartSignal)]
pub struct RequestDiscoverRooms {
    pub homeserver: String,
    pub query: String,
}

#[derive(Serialize, RustSignal)]
pub struct DiscoverRoomsResponse {
    pub homeserver: String,
    pub query: String,
    pub rooms: Vec<DiscoverRoomData>,
}

#[derive(Serialize, SignalPiece)]
pub struct DiscoverRoomData {
    pub name: String,
    pub alias: String,
}
