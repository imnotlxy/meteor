//! Entry point of the Rust-side Matrix client hub.

mod client;
mod handlers;
mod mock_data;
mod signals;

use rinf::{dart_shutdown, write_interface};
use tokio::spawn;

write_interface!();

#[tokio::main(flavor = "current_thread")]
async fn main() {
    spawn(client::try_restore_session());

    spawn(handlers::handle_login_requests());
    spawn(handlers::handle_logout_requests());
    spawn(handlers::handle_room_list_requests());
    spawn(handlers::handle_chat_messages_requests());
    spawn(handlers::handle_send_chat_message_requests());
    spawn(handlers::handle_discover_rooms_requests());
    spawn(handlers::handle_direct_chat_users_requests());
    spawn(handlers::handle_account_info_requests());

    dart_shutdown().await;
}
