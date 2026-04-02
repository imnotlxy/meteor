use std::time::{SystemTime, UNIX_EPOCH};

use crate::signals::ChatMessageData;

pub const CURRENT_USER_ID: &str = "me";
pub const CURRENT_USER_NAME: &str = "Me";

pub fn room_messages(room_id: &str) -> Vec<ChatMessageData> {
    let room_name = room_name_for(room_id);
    vec![
        chat_message(
            "m1",
            "alice",
            "Alice",
            format!("Hey everyone in {room_name}! How is the project going?"),
            60 * 60,
            false,
        ),
        chat_message(
            "m2",
            "bob",
            "Bob",
            "Pretty good! I just finished the new dashboard layout.",
            58 * 60,
            false,
        ),
        chat_message(
            "m3",
            "bob",
            "Bob",
            "Still need to hook up the API though.",
            57 * 60,
            false,
        ),
        chat_message(
            "m4",
            "alice",
            "Alice",
            "Nice work! Let me know if you need help with the endpoints.",
            55 * 60,
            false,
        ),
        chat_message(
            "m5",
            CURRENT_USER_ID,
            CURRENT_USER_NAME,
            "I can help with that! I just wrapped up the auth module.",
            50 * 60,
            true,
        ),
        chat_message(
            "m6",
            CURRENT_USER_ID,
            CURRENT_USER_NAME,
            "The token refresh logic was tricky but it is working now.",
            49 * 60,
            true,
        ),
        chat_message(
            "m7",
            "charlie",
            "Charlie",
            "Great progress team!",
            45 * 60,
            false,
        ),
        chat_message(
            "m8",
            "alice",
            "Alice",
            "By the way, the design team shared updated mockups. They look really clean.",
            40 * 60,
            false,
        ),
        chat_message(
            "m9",
            "bob",
            "Bob",
            "Awesome, I will check those out right away.",
            38 * 60,
            false,
        ),
        chat_message(
            "m10",
            CURRENT_USER_ID,
            CURRENT_USER_NAME,
            "Same here. Are they in the shared Figma?",
            35 * 60,
            true,
        ),
        chat_message(
            "m11",
            "alice",
            "Alice",
            "Yes, I just updated the link in the project channel.",
            33 * 60,
            false,
        ),
        chat_message(
            "m12",
            "charlie",
            "Charlie",
            "Should we schedule a sync for tomorrow morning?",
            30 * 60,
            false,
        ),
        chat_message(
            "m13",
            "charlie",
            "Charlie",
            "I think it would help to align on priorities before the sprint ends.",
            29 * 60,
            false,
        ),
        chat_message("m14", "bob", "Bob", "Works for me! 10am?", 25 * 60, false),
        chat_message(
            "m15",
            CURRENT_USER_ID,
            CURRENT_USER_NAME,
            "10am sounds good.",
            20 * 60,
            true,
        ),
        chat_message(
            "m16",
            "alice",
            "Alice",
            "Perfect, I will send out a calendar invite.",
            15 * 60,
            false,
        ),
    ]
}

pub fn typing_users(room_id: &str) -> Vec<String> {
    if room_id == "9" {
        Vec::new()
    } else {
        vec!["Alice".to_owned()]
    }
}

pub fn create_sent_message(room_id: &str, body: String) -> ChatMessageData {
    ChatMessageData {
        id: format!("sent_{room_id}_{}", now_timestamp_millis()),
        sender_id: CURRENT_USER_ID.to_owned(),
        sender_name: CURRENT_USER_NAME.to_owned(),
        body,
        timestamp_millis: now_timestamp_millis(),
        is_me: true,
    }
}

fn chat_message(
    id: &str,
    sender_id: &str,
    sender_name: &str,
    body: impl Into<String>,
    seconds_ago: i64,
    is_me: bool,
) -> ChatMessageData {
    ChatMessageData {
        id: id.to_owned(),
        sender_id: sender_id.to_owned(),
        sender_name: sender_name.to_owned(),
        body: body.into(),
        timestamp_millis: timestamp_millis_before(seconds_ago),
        is_me,
    }
}

fn room_name_for(room_id: &str) -> &str {
    match room_id {
        "1" => "General Discussion",
        "2" => "Project Alpha Team",
        "3" => "Random",
        "4" => "Design Team",
        "5" => "Engineering",
        "6" => "Marketing Updates",
        "7" => "HR Announcements",
        "8" => "Long Chat",
        "9" => "Empty Chat",
        "10" => "Archived Project",
        _ => "Room",
    }
}

pub fn timestamp_millis_before(seconds_ago: i64) -> i64 {
    now_timestamp_millis() - seconds_ago * 1000
}

fn now_timestamp_millis() -> i64 {
    let duration = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default();
    duration.as_millis() as i64
}
