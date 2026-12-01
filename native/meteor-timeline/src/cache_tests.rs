//! What an entry keeps of its event once read: reading an item again parses
//! nothing in full, and a better copy of an event starts over.

use crate::{
    event::{Encryption, take_reads},
    item::ItemContent,
    testing::{
        ALICE, BOB, DISCLOSED, ME, Room, edit, encrypted, item_id, message, poll_start, reaction,
        redaction, stored_as, text, vote,
    },
};
use meteor_dto::MessageContent;
use serde_json::json;

const VOTES: usize = 20;

/// How many events reading `id` once reads in full, the first time and then
/// again.
fn reads_of(room: &Room, id: &str) -> (usize, usize) {
    take_reads();
    assert!(room.item(&item_id(id)).is_some());
    let first = take_reads();
    assert!(room.item(&item_id(id)).is_some());
    (first, take_reads())
}

#[test]
fn a_message_is_read_in_full_once() {
    let room = Room::with(&[text("$m", ALICE, 1, "hi")]);
    assert_eq!(reads_of(&room, "$m"), (1, 0));
}

#[test]
fn an_edited_message_reads_neither_itself_nor_its_edits_again() {
    let room = Room::with(&[
        text("$m", ALICE, 1, "hi"),
        edit("$e1", ALICE, 2, "$m", "one"),
        edit("$e2", ALICE, 3, "$m", "two"),
    ]);
    assert_eq!(reads_of(&room, "$m"), (2, 0));
    assert_eq!(room.message("$m").body, "two");
}

#[test]
fn a_poll_reads_none_of_its_votes_again() {
    let mut room = Room::with(&[poll_start("$p", ALICE, 1, DISCLOSED, 1)]);
    for voter in 0..VOTES {
        let (id, sender) = (format!("$v{voter}"), format!("@voter{voter}:localhost"));
        room.apply(&vote(&id, &sender, 2, "$p", &["yes"]));
    }
    assert_eq!(reads_of(&room, "$p"), (VOTES + 1, 0));
}

#[test]
fn a_state_event_is_read_in_full_once() {
    let mut member = crate::testing::event(
        "m.room.member",
        "$join",
        BOB,
        1,
        json!({ "membership": "join" }),
    );
    member["state_key"] = json!(BOB);
    let room = Room::with(&[member]);
    assert_eq!(reads_of(&room, "$join"), (1, 0));
}

#[test]
fn reactions_are_never_read_in_full() {
    let room = Room::with(&[
        text("$m", ALICE, 1, "hi"),
        reaction("$r1", BOB, 2, "$m", "👍"),
        reaction("$r2", ME, 3, "$m", "👍"),
    ]);
    assert_eq!(reads_of(&room, "$m"), (1, 0));
    assert_eq!(room.message("$m").reactions.len(), 1);
}

#[test]
fn an_edit_arriving_after_a_read_shows() {
    let mut room = Room::with(&[text("$m", ALICE, 1, "hi")]);
    assert_eq!(room.message("$m").body, "hi");

    room.apply(&edit("$e", ALICE, 2, "$m", "edited"));
    assert_eq!(room.message("$m").body, "edited");

    room.apply(&edit("$later", ALICE, 3, "$m", "again"));
    assert_eq!(room.message("$m").body, "again");
}

#[test]
fn redacting_an_edit_that_was_read_brings_back_the_one_before_it() {
    let mut room = Room::with(&[
        text("$m", ALICE, 1, "hi"),
        edit("$e", ALICE, 2, "$m", "edited"),
    ]);
    assert_eq!(room.message("$m").body, "edited");

    room.apply(&redaction("$gone", ALICE, 3, "$e"));
    assert_eq!(room.message("$m").body, "hi");
    assert!(!room.message("$m").is_edited);
}

#[test]
fn a_redaction_arriving_after_a_read_takes_the_message() {
    let mut room = Room::with(&[text("$m", ALICE, 1, "hi")]);
    assert_eq!(room.message("$m").body, "hi");

    room.apply(&redaction("$gone", ALICE, 2, "$m"));
    let item = room.item(&item_id("$m"));
    assert!(matches!(
        item.map(|item| item.content),
        Some(ItemContent::Redacted(Some(_)))
    ));
}

#[test]
fn a_stripped_copy_arriving_after_a_read_takes_the_message() {
    let mut room = Room::with(&[text("$m", ALICE, 1, "hi")]);
    assert_eq!(room.message("$m").body, "hi");

    let mut stripped = message("$m", ALICE, 1, json!({}));
    stripped["unsigned"] = json!({ "redacted_because": redaction("$gone", ALICE, 2, "$m") });
    room.apply(&stripped);
    let item = room.item(&item_id("$m"));
    assert!(matches!(
        item.map(|item| item.content),
        Some(ItemContent::Redacted(Some(_)))
    ));
}

#[test]
fn a_message_decrypted_after_a_read_shows() {
    let mut room = Room::new();
    room.apply_stored(stored_as(
        &encrypted("$m", ALICE, 1, None),
        Encryption::Undecryptable,
    ));
    assert!(room.message("$m").content == MessageContent::UnableToDecrypt);

    room.apply_stored(stored_as(
        &text("$m", ALICE, 1, "hi"),
        Encryption::Decrypted,
    ));
    assert_eq!(room.message("$m").body, "hi");
    assert_eq!(reads_of(&room, "$m").1, 0);
}

#[test]
fn an_edit_decrypted_after_a_read_applies() {
    let mut room = Room::new();
    room.apply_stored(stored_as(
        &text("$m", ALICE, 1, "hi"),
        Encryption::Decrypted,
    ));
    let relates_to = json!({ "rel_type": "m.replace", "event_id": "$m" });
    room.apply_stored(stored_as(
        &encrypted("$e", ALICE, 2, Some(relates_to)),
        Encryption::Undecryptable,
    ));
    assert_eq!(room.message("$m").body, "hi");
    assert!(room.message("$e").content == MessageContent::UnableToDecrypt);

    room.apply_stored(stored_as(
        &edit("$e", ALICE, 2, "$m", "edited"),
        Encryption::Decrypted,
    ));
    assert_eq!(room.message("$m").body, "edited");
}

#[test]
fn a_reply_keeps_what_it_quotes_through_a_better_copy() {
    let reply = |body: &str| {
        message(
            "$r",
            ALICE,
            2,
            json!({
                "msgtype": "m.text",
                "body": body,
                "m.relates_to": { "m.in_reply_to": { "event_id": "$m" } },
            }),
        )
    };
    let quoted = |room: &Room| room.item(&item_id("$r")).and_then(|item| item.reply_to);
    let mut room = Room::new();
    let mut hidden = encrypted("$r", ALICE, 2, None);
    hidden["content"]["m.relates_to"] = json!({ "m.in_reply_to": { "event_id": "$m" } });
    room.apply_stored(stored_as(&hidden, Encryption::Undecryptable));
    assert_eq!(quoted(&room).as_deref(), Some("$m"));

    room.apply_stored(stored_as(&reply("hello"), Encryption::Decrypted));
    assert_eq!(quoted(&room).as_deref(), Some("$m"));
    assert_eq!(room.message("$r").body, "hello");

    let mut stripped = message("$r", ALICE, 2, json!({}));
    stripped["unsigned"] = json!({ "redacted_because": redaction("$gone", ALICE, 3, "$r") });
    room.apply(&stripped);
    assert_eq!(quoted(&room), None);
}

#[test]
fn a_vote_arriving_after_a_read_counts_and_a_redacted_one_no_longer_does() {
    let mut room = Room::with(&[poll_start("$p", ALICE, 1, DISCLOSED, 1)]);
    let votes = |room: &Room| match room.message("$p").content {
        MessageContent::Poll { poll } => poll.total_votes,
        _ => panic!("no poll"),
    };
    assert_eq!(votes(&room), Some(0));

    room.apply(&vote("$v", BOB, 2, "$p", &["yes"]));
    assert_eq!(votes(&room), Some(1));

    room.apply(&redaction("$gone", BOB, 3, "$v"));
    assert_eq!(votes(&room), Some(0));
}

#[test]
fn a_reaction_arriving_after_a_read_shows_and_a_redacted_one_goes() {
    let mut room = Room::with(&[text("$m", ALICE, 1, "hi")]);
    assert!(room.message("$m").reactions.is_empty());

    room.apply(&reaction("$r", BOB, 2, "$m", "👍"));
    assert_eq!(room.message("$m").reactions.len(), 1);

    room.apply(&redaction("$gone", BOB, 3, "$r"));
    assert!(room.message("$m").reactions.is_empty());
}
