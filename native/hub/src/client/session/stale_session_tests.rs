//! Commands queued by one account while the user switches to another: each
//! must fail without a single request reaching the next account's homeserver.

use crate::client::{
    account::profile::deactivate_account,
    encryption::verification::reset_backup,
    messages::actions::{OutgoingText, send_room_message},
    rooms::list::leave_joined_room,
    session::lifecycle::{
        MAIN_SESSION_TESTS, current_session, replace_client_for_tests, run_in_session,
    },
    testing::homeserver::{RECORDED_ROOM_ID, Requests, recorded_client},
    timeline::{TimelineTarget, ensure_room_timeline, remove_room_timeline},
};
use crate::error::{ErrorCode, HubResult};
use std::{fmt::Debug, sync::Arc, time::Duration};

/// Installs a client of the next account and returns the session the stale
/// commands were issued in, the one it replaced.
async fn switch_to_next_account() -> (u64, Requests) {
    let issued = current_session();
    let (client, requests) = recorded_client("NEXT").await;
    replace_client_for_tests(Some(Arc::new(client))).await;
    (issued, requests)
}

fn assert_rejected<T: Debug>(command: &str, result: HubResult<T>) {
    match result {
        Err(error) => assert_eq!(error.code, ErrorCode::SessionEnded, "{command}: {error:?}"),
        Ok(value) => panic!("{command} ran in the next session: {value:?}"),
    }
}

#[tokio::test]
async fn destructive_commands_of_a_replaced_session_leave_the_next_account_alone() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let (issued, requests) = switch_to_next_account().await;

    let deactivated = run_in_session(issued, deactivate_account("password".to_owned())).await;
    let reset = run_in_session(issued, reset_backup()).await;
    let left = run_in_session(issued, leave_joined_room(RECORDED_ROOM_ID)).await;

    replace_client_for_tests(None).await;
    assert_rejected("deactivate_account", deactivated);
    assert_rejected("reset_backup", reset);
    assert_rejected("leave_joined_room", left);
    // The client's own end-to-end encryption setup keeps querying and
    // uploading keys in the background, so only the commands' requests count.
    let destructive = requests
        .beyond_sync()
        .into_iter()
        .filter(|line| {
            line.contains("/account/deactivate")
                || line.contains("/leave")
                || line.contains("/room_keys/")
                || line.starts_with("PUT ")
        })
        .collect::<Vec<_>>();
    assert_eq!(destructive, Vec::<String>::new());
}

#[tokio::test]
async fn a_message_of_a_replaced_session_is_not_sent_through_the_next_accounts_timeline() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let (issued, requests) = switch_to_next_account().await;
    let Ok(next_timeline) = ensure_room_timeline(RECORDED_ROOM_ID).await else {
        panic!("the next account's timeline could not be opened");
    };
    let items_before = next_timeline.timeline.items().await.len();

    let sent = run_in_session(
        issued,
        send_room_message(
            TimelineTarget::room(RECORDED_ROOM_ID),
            OutgoingText::plain("meant for the previous account"),
            None,
        ),
    )
    .await;
    // The send queue would send a local echo in the background.
    tokio::time::sleep(Duration::from_millis(200)).await;

    let items_after = next_timeline.timeline.items().await.len();
    let sends = requests
        .beyond_sync()
        .into_iter()
        .filter(|line| line.contains("/send/"))
        .collect::<Vec<_>>();
    remove_room_timeline(RECORDED_ROOM_ID).await;
    replace_client_for_tests(None).await;
    assert_rejected("send_room_message", sent);
    assert_eq!(items_after, items_before);
    assert_eq!(sends, Vec::<String>::new());
}
