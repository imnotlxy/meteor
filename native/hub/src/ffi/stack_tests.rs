//! Commands run on the hub thread, whose stack is all that the deepest poll
//! of a command and the SDK calls it awaits get.

use super::{issued_command, runtime::start_hub_runtime};
use crate::client::{
    FOCUSED_EVENT_ID, FOCUSED_ROOM_ID, MAIN_SESSION_TESTS, TimelineTarget, close_timeline,
    focused_room_client, replace_client_for_tests,
};
use serde_json::json;
use std::sync::Arc;

/// A room opened on unread messages the live timeline has not loaded shows
/// them in a timeline focused with `/context`. In debug builds this took
/// about 2,075 KiB of stack while all commands shared one poll frame, past
/// the hub thread's 2 MiB; with each command boxed on its own, about 810 KiB.
#[tokio::test]
async fn opening_a_focused_timeline_fits_the_hub_thread_stack() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    replace_client_for_tests(Some(Arc::new(focused_room_client().await))).await;
    let args = json!({ "roomId": FOCUSED_ROOM_ID, "focusedEventId": FOCUSED_EVENT_ID });
    let command = issued_command(
        "focused_timeline_open".to_owned(),
        args.to_string(),
        Vec::new(),
    );

    let Some(hub) = start_hub_runtime() else {
        panic!("the hub runtime did not start");
    };
    let result = hub.spawn(command).await;

    close_timeline(TimelineTarget {
        room_id: FOCUSED_ROOM_ID,
        thread_root_event_id: None,
        focused_event_id: Some(FOCUSED_EVENT_ID),
    })
    .await;
    replace_client_for_tests(None).await;
    match result {
        Ok(Ok(_)) => {}
        Ok(Err(error)) => panic!("opening the focused timeline failed: {error:?}"),
        Err(error) => panic!("the command did not finish: {error:?}"),
    }
}
