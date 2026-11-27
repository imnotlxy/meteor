//! Behaviour of the aggregator: order independence first, then each kind of
//! aggregation, which the permutations then hold for any order.

use crate::{
    aggregator::{LocalAggregation, LocalEvent},
    event::Encryption,
    item::{DirtySet, ItemContent, ItemId, LocalSendState},
    testing::{
        ALICE, BOB, DISCLOSED, MALLORY, ME, MODERATOR, Room, UNDISCLOSED, edit, encrypted, event,
        for_each_permutation, item_id, message, poll_edit, poll_end, poll_start, power_levels_of,
        reaction, redaction, stored_as, text, user, vote,
    },
};
use meteor_dto::{
    ChangedIdentityData, ChatFailedChangeData, ChatMessageSendState, ChatPollData,
    ChatSendFailureData, MessageContent,
};
use ruma::{MilliSecondsSinceUnixEpoch, OwnedTransactionId, UInt};
use serde_json::{Value, json};
use std::collections::BTreeSet;

fn ts(millis: u32) -> MilliSecondsSinceUnixEpoch {
    MilliSecondsSinceUnixEpoch(UInt::from(millis))
}

fn txn(id: &str) -> OwnedTransactionId {
    id.into()
}

/// Applies `events` in every order, checking each time that the room ends up
/// reading the same and that no item changed without being reported dirty.
fn assert_any_order_reads_the_same(events: &[Value]) {
    let plain = events
        .iter()
        .map(|event| (event.clone(), Encryption::Plain))
        .collect::<Vec<_>>();
    assert_any_order_of_copies_reads_the_same(&plain);
}

fn assert_any_order_of_copies_reads_the_same(events: &[(Value, Encryption)]) {
    let mut in_given_order = Room::new();
    for (event, encryption) in events {
        in_given_order.apply_stored(stored_as(event, *encryption));
    }
    let expected = in_given_order.rendered();
    assert!(!expected.is_empty());
    for_each_permutation(events.len(), |order| {
        let mut room = Room::new();
        let mut shown = Vec::new();
        for index in order {
            let (event, encryption) = &events[*index];
            let dirty = room.apply_stored(stored_as(event, *encryption));
            let now = room.rendered();
            assert_only_dirty_items_changed(&shown, &now, &dirty, order);
            shown = now;
        }
        assert_eq!(shown, expected, "applied in order {order:?}");
    });
}

fn assert_only_dirty_items_changed(
    before: &[(ItemId, Vec<u8>)],
    after: &[(ItemId, Vec<u8>)],
    dirty: &DirtySet,
    order: &[usize],
) {
    let before = before.iter().collect::<BTreeSet<_>>();
    let after = after.iter().collect::<BTreeSet<_>>();
    for (id, _) in before.symmetric_difference(&after) {
        assert!(dirty.contains(id), "{id:?} changed unreported in {order:?}");
    }
}

fn voters(poll: &ChatPollData, answer: &str) -> Vec<String> {
    poll.answers
        .iter()
        .filter(|candidate| candidate.id == answer)
        .flat_map(|answer| answer.voters.iter().map(|voter| voter.user_id.clone()))
        .collect()
}

fn poll_of(room: &Room, id: &str) -> ChatPollData {
    match room.message(id).content {
        MessageContent::Poll { poll } => poll,
        _ => panic!("{id} is a poll"),
    }
}

#[test]
fn edits_read_the_same_in_any_order() {
    assert_any_order_reads_the_same(&[
        text("$m", ALICE, 1, "original"),
        edit("$e1", ALICE, 2, "$m", "first"),
        edit("$e2", ALICE, 3, "$m", "second"),
        edit("$forged", MALLORY, 4, "$m", "forged"),
        edit("$e3", ALICE, 5, "$m", "redacted"),
        redaction("$r", ALICE, 6, "$e3"),
    ]);
}

#[test]
fn reactions_read_the_same_in_any_order() {
    assert_any_order_reads_the_same(&[
        text("$m", ALICE, 1, "hi"),
        reaction("$a", BOB, 2, "$m", "👍"),
        reaction("$b", ME, 3, "$m", "👍"),
        reaction("$c", BOB, 4, "$m", "🎉"),
        reaction("$d", ALICE, 5, "$m", "🎉"),
        redaction("$r", BOB, 6, "$c"),
    ]);
}

#[test]
fn a_redaction_reads_the_same_in_any_order() {
    assert_any_order_reads_the_same(&[
        text("$m", ALICE, 1, "hi"),
        text("$reply", BOB, 2, "unrelated"),
        edit("$e", ALICE, 3, "$m", "edited"),
        reaction("$a", BOB, 4, "$m", "👍"),
        redaction("$r1", MODERATOR, 5, "$m"),
        redaction("$r2", ALICE, 6, "$m"),
        redaction("$r3", ALICE, 7, "$r1"),
    ]);
}

#[test]
fn a_poll_reads_the_same_in_any_order() {
    assert_any_order_reads_the_same(&[
        poll_start("$p", ALICE, 1, DISCLOSED, 1),
        vote("$v1", BOB, 2, "$p", &["yes"]),
        vote("$v2", BOB, 3, "$p", &["no"]),
        poll_end("$forged", MALLORY, 4, "$p"),
        vote("$v3", ME, 5, "$p", &["yes"]),
        poll_end("$end", MODERATOR, 6, "$p"),
        vote("$late", ALICE, 7, "$p", &["yes"]),
    ]);
}

#[test]
fn a_poll_with_edits_and_a_redacted_end_reads_the_same_in_any_order() {
    assert_any_order_reads_the_same(&[
        poll_start("$p", ALICE, 1, DISCLOSED, 1),
        poll_edit("$e1", ALICE, 2, "$p", "Dinner?"),
        poll_end("$end", ALICE, 3, "$p"),
        redaction("$r", ALICE, 4, "$end"),
        poll_edit("$e2", ALICE, 5, "$p", "Breakfast?"),
        poll_end("$later", MODERATOR, 6, "$p"),
        poll_edit("$e3", ALICE, 7, "$p", "Too late?"),
    ]);
}

#[test]
fn copies_of_one_event_settle_the_same_in_any_order() {
    let mut stripped = message("$m", ALICE, 1, json!({}));
    stripped["unsigned"] = json!({ "redacted_because": redaction("$r", BOB, 2, "$m") });
    let mut with_age = text("$m", ALICE, 1, "hi");
    with_age["unsigned"] = json!({ "age": 5 });
    assert_any_order_reads_the_same(&[
        text("$m", ALICE, 1, "hi"),
        with_age,
        stripped,
        reaction("$a", BOB, 3, "$m", "👍"),
    ]);
}

#[test]
fn encrypted_and_decrypted_copies_read_the_same_in_any_order() {
    let replaces = json!({ "rel_type": "m.replace", "event_id": "$m" });
    assert_any_order_of_copies_reads_the_same(&[
        (encrypted("$m", ALICE, 1, None), Encryption::Undecryptable),
        (text("$m", ALICE, 1, "secret"), Encryption::Decrypted),
        (
            encrypted("$e", ALICE, 2, Some(replaces)),
            Encryption::Undecryptable,
        ),
        (edit("$e", ALICE, 2, "$m", "edited"), Encryption::Decrypted),
        (
            edit("$plain", ALICE, 3, "$m", "injected"),
            Encryption::Plain,
        ),
        (reaction("$a", BOB, 4, "$m", "👍"), Encryption::Plain),
    ]);
}

#[test]
fn the_latest_valid_edit_shows_and_is_named() {
    let room = Room::with(&[
        text("$m", ALICE, 1, "original"),
        edit("$late", ALICE, 3, "$m", "second"),
        edit("$early", ALICE, 2, "$m", "first"),
    ]);
    let shown = room.message("$m");
    assert_eq!(shown.body, "second");
    assert!(shown.is_edited);
    assert_eq!(shown.latest_edit_event_id.as_deref(), Some("$late"));
}

#[test]
fn an_edit_is_no_item_of_its_own_valid_or_not() {
    let room = Room::with(&[
        text("$m", ALICE, 1, "original"),
        edit("$e", ALICE, 2, "$m", "edited"),
        edit("$forged", MALLORY, 3, "$m", "forged"),
    ]);
    assert!(room.item(&item_id("$e")).is_none());
    assert!(room.item(&item_id("$forged")).is_none());
}

/// CVE-2026-45057: whoever can send to a room must not be able to rewrite
/// what someone else said.
#[test]
fn an_edit_by_someone_else_changes_nothing() {
    let room = Room::with(&[
        text("$m", ALICE, 1, "original"),
        edit("$forged", MALLORY, 2, "$m", "forged"),
    ]);
    let shown = room.message("$m");
    assert_eq!(shown.body, "original");
    assert!(!shown.is_edited);
    assert_eq!(shown.latest_edit_event_id, None);
}

#[test]
fn a_forged_edit_cannot_hide_behind_a_later_timestamp() {
    let room = Room::with(&[
        text("$m", ALICE, 1, "original"),
        edit("$e", ALICE, 2, "$m", "edited"),
        edit("$forged", MALLORY, 3, "$m", "forged"),
    ]);
    assert_eq!(room.message("$m").body, "edited");
}

#[test]
fn a_forged_edit_bundled_by_the_homeserver_changes_nothing() {
    let mut original = text("$m", ALICE, 1, "original");
    original["unsigned"] =
        json!({ "m.relations": { "m.replace": edit("$forged", MALLORY, 2, "$m", "forged") } });
    assert_eq!(Room::with(&[original]).message("$m").body, "original");
}

#[test]
fn a_bundled_edit_of_the_sender_applies() {
    let mut original = text("$m", ALICE, 1, "original");
    original["unsigned"] =
        json!({ "m.relations": { "m.replace": edit("$e", ALICE, 2, "$m", "edited") } });
    assert_eq!(Room::with(&[original]).message("$m").body, "edited");
}

#[test]
fn a_plaintext_edit_cannot_replace_a_decrypted_message() {
    let mut room = Room::new();
    room.apply_stored(stored_as(
        &text("$m", ALICE, 1, "secret"),
        Encryption::Decrypted,
    ));
    room.apply(&edit("$plain", ALICE, 2, "$m", "injected by the server"));
    assert_eq!(room.message("$m").body, "secret");

    room.apply_stored(stored_as(
        &edit("$e", ALICE, 3, "$m", "edited"),
        Encryption::Decrypted,
    ));
    assert_eq!(room.message("$m").body, "edited");
}

#[test]
fn an_edit_of_an_edit_or_of_another_type_does_not_count() {
    let mut other_type = edit("$type", ALICE, 3, "$m", "other type");
    other_type["type"] = json!("m.sticker");
    let room = Room::with(&[
        text("$m", ALICE, 1, "original"),
        edit("$e", ALICE, 2, "$m", "edited"),
        edit("$chain", ALICE, 3, "$e", "chained"),
        other_type,
    ]);
    assert_eq!(room.message("$m").body, "edited");
}

#[test]
fn an_edit_that_cannot_be_read_leaves_the_one_before_it() {
    let mut broken = edit("$broken", ALICE, 3, "$m", "x");
    broken["content"]["m.new_content"] = json!({ "msgtype": 7 });
    let room = Room::with(&[
        text("$m", ALICE, 1, "original"),
        edit("$e", ALICE, 2, "$m", "edited"),
        broken,
    ]);
    assert_eq!(room.message("$m").body, "edited");
}

#[test]
fn redacting_an_edit_brings_back_the_one_before_it() {
    let mut room = Room::with(&[
        text("$m", ALICE, 1, "original"),
        edit("$e1", ALICE, 2, "$m", "first"),
        edit("$e2", ALICE, 3, "$m", "second"),
    ]);
    let dirty = room.apply(&redaction("$r", ALICE, 4, "$e2"));
    assert!(dirty.contains(&item_id("$m")));
    assert_eq!(room.message("$m").body, "first");
}

#[test]
fn an_edit_keeps_the_reply_it_replaces_in() {
    let room = Room::with(&[
        message(
            "$m",
            ALICE,
            1,
            json!({
                "msgtype": "m.text",
                "body": "> <@bob:localhost> quote\n\nanswer",
                "m.relates_to": { "m.in_reply_to": { "event_id": "$quoted" } },
            }),
        ),
        edit("$e", ALICE, 2, "$m", "better answer"),
    ]);
    let shown = room.message("$m");
    assert_eq!(shown.body, "better answer");
    assert_eq!(shown.reply_to_event_id.as_deref(), Some("$quoted"));
}

#[test]
fn a_decrypted_copy_takes_the_place_of_the_undecryptable_one() {
    let mut room = Room::new();
    room.apply_stored(stored_as(
        &encrypted("$m", ALICE, 1, None),
        Encryption::Undecryptable,
    ));
    assert!(room.message("$m").content == MessageContent::UnableToDecrypt);

    let dirty = room.apply_stored(stored_as(
        &text("$m", ALICE, 1, "hi"),
        Encryption::Decrypted,
    ));
    assert!(dirty.contains(&item_id("$m")));
    assert_eq!(room.message("$m").body, "hi");

    room.apply_stored(stored_as(
        &encrypted("$m", ALICE, 1, None),
        Encryption::Undecryptable,
    ));
    assert_eq!(room.message("$m").body, "hi");
}

#[test]
fn an_edit_decrypted_late_applies_then() {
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

    let dirty = room.apply_stored(stored_as(
        &edit("$e", ALICE, 2, "$m", "edited"),
        Encryption::Decrypted,
    ));
    assert!(dirty.contains(&item_id("$m")));
    assert_eq!(room.message("$m").body, "edited");
    assert!(room.item(&item_id("$e")).is_none());
}

#[test]
fn reactions_group_by_key_with_one_per_sender() {
    let room = Room::with(&[
        text("$m", ALICE, 1, "hi"),
        reaction("$b", BOB, 3, "$m", "👍"),
        reaction("$a", ME, 2, "$m", "👍"),
        reaction("$twice", BOB, 4, "$m", "👍"),
        reaction("$c", BOB, 5, "$m", "🎉"),
    ]);
    let reactions = room.message("$m").reactions;
    assert_eq!(reactions.len(), 2);
    assert_eq!(reactions[0].key, "👍");
    assert_eq!(reactions[0].count, 2);
    assert!(reactions[0].is_me);
    assert_eq!(reactions[0].senders[0].user_id, ME);
    assert!(!reactions[1].is_me);
}

#[test]
fn reaction_senders_put_the_own_user_first_then_order_by_time() {
    let room = Room::with(&[
        text("$m", ALICE, 1, "hi"),
        reaction("$a", BOB, 3, "$m", "👍"),
        reaction("$b", ALICE, 2, "$m", "👍"),
        reaction("$c", ME, 4, "$m", "👍"),
    ]);
    let senders = room.message("$m").reactions[0]
        .senders
        .iter()
        .map(|sender| sender.user_id.clone())
        .collect::<Vec<_>>();
    assert_eq!(senders, [ME, ALICE, BOB]);
}

#[test]
fn reacting_again_does_not_move_a_group() {
    let shown = |events: &[Value]| {
        Room::with(events)
            .message("$m")
            .reactions
            .iter()
            .map(|group| group.key.clone())
            .collect::<Vec<_>>()
    };
    let first = [
        text("$m", ALICE, 0, "hi"),
        reaction("$a1", ALICE, 1, "$m", "A"),
        reaction("$b", BOB, 2, "$m", "B"),
    ];
    assert_eq!(shown(&first), ["A", "B"]);

    let mut again = first.to_vec();
    again.push(reaction("$a2", ALICE, 3, "$m", "A"));
    assert_eq!(shown(&again), ["A", "B"]);

    again.push(redaction("$r", ALICE, 4, "$a2"));
    assert_eq!(shown(&again), ["A", "B"]);
}

#[test]
fn a_group_takes_the_place_of_its_earliest_reaction_left() {
    let room = Room::with(&[
        text("$m", ALICE, 0, "hi"),
        reaction("$a1", ALICE, 1, "$m", "A"),
        reaction("$b", BOB, 2, "$m", "B"),
        reaction("$a2", BOB, 3, "$m", "A"),
        redaction("$r", ALICE, 4, "$a1"),
    ]);
    let keys = room.message("$m").reactions;
    assert_eq!(keys[0].key, "B");
    assert_eq!(keys[1].key, "A");
}

#[test]
fn redacting_a_reaction_dirties_the_message_and_removes_it() {
    let mut room = Room::with(&[
        text("$m", ALICE, 1, "hi"),
        reaction("$a", BOB, 2, "$m", "👍"),
    ]);
    let dirty = room.apply(&redaction("$r", BOB, 3, "$a"));
    assert!(dirty.contains(&item_id("$m")));
    assert!(room.message("$m").reactions.is_empty());
}

#[test]
fn the_shortcode_of_an_image_reaction_comes_from_its_first_sender_who_gave_one() {
    let key = "mxc://localhost/party";
    let mut with_shortcode = reaction("$b", ALICE, 3, "$m", key);
    with_shortcode["content"]["com.beeper.reaction.shortcode"] = json!(":party:");
    let mut on_emoji = reaction("$c", ALICE, 3, "$m", "👍");
    on_emoji["content"]["com.beeper.reaction.shortcode"] = json!(":ignored:");
    let room = Room::with(&[
        text("$m", ALICE, 1, "hi"),
        reaction("$a", BOB, 2, "$m", key),
        with_shortcode,
        on_emoji,
    ]);
    let reactions = room.message("$m").reactions;
    let shortcode_of = |key: &str| {
        reactions
            .iter()
            .find(|group| group.key == key)
            .and_then(|group| group.shortcode.as_deref())
    };
    assert_eq!(shortcode_of(key), Some(":party:"));
    assert_eq!(shortcode_of("👍"), None);
}

#[test]
fn a_redacted_message_keeps_who_did_it_and_nothing_of_what_it_said() {
    let room = Room::with(&[
        message(
            "$m",
            ALICE,
            1,
            json!({
                "msgtype": "m.text",
                "body": "hi",
                "m.relates_to": { "m.in_reply_to": { "event_id": "$quoted" } },
            }),
        ),
        reaction("$a", BOB, 2, "$m", "👍"),
        redaction("$r", MODERATOR, 3, "$m"),
    ]);
    let shown = room.message("$m");
    let MessageContent::Redacted { redaction: deleted } = shown.content else {
        panic!("the message reads as deleted");
    };
    assert_eq!(deleted.redacted_by_id.as_deref(), Some(MODERATOR));
    assert_eq!(deleted.reason.as_deref(), Some("spam"));
    assert_eq!(shown.body, "");
    assert!(shown.reactions.is_empty());
    assert_eq!(shown.reply_to_event_id, None);
    assert!(!shown.can_delete);
    assert!(!shown.can_forward);
}

#[test]
fn a_stripped_event_names_its_redaction_from_unsigned() {
    let mut stripped = message("$m", ALICE, 1, json!({}));
    stripped["unsigned"] = json!({ "redacted_because": redaction("$r", ME, 2, "$m") });
    let shown = Room::with(&[stripped]).message("$m");
    let MessageContent::Redacted { redaction: deleted } = shown.content else {
        panic!("the message reads as deleted");
    };
    assert!(deleted.is_redacted_by_me);
}

#[test]
fn a_stripped_event_whose_redaction_is_unusable_still_reads_as_deleted() {
    let mut stripped = message("$m", ALICE, 1, json!({}));
    stripped["unsigned"] = json!({ "redacted_because": { "unexpected": true } });
    let shown = Room::with(&[stripped]).message("$m");
    let MessageContent::Redacted { redaction: deleted } = shown.content else {
        panic!("the message reads as deleted");
    };
    assert_eq!(deleted.redacted_by_id, None);
}

#[test]
fn v11_redactions_name_their_target_in_the_content_and_older_ones_at_the_top() {
    let mut older = event("m.room.redaction", "$r", ALICE, 2, json!({}));
    older["redacts"] = json!("$m");
    let room = Room::with(&[text("$m", ALICE, 1, "hi"), older]);
    assert!(room.message("$m").content.redaction().is_some());
}

#[test]
fn redacting_a_redaction_does_not_bring_the_message_back() {
    let room = Room::with(&[
        text("$m", ALICE, 1, "hi"),
        redaction("$r", ALICE, 2, "$m"),
        redaction("$r2", ALICE, 3, "$r"),
    ]);
    assert!(room.message("$m").content.redaction().is_some());
}

#[test]
fn a_stripped_edit_known_as_one_stays_hidden() {
    let mut stripped = message("$e", ALICE, 2, json!({}));
    stripped["unsigned"] = json!({ "redacted_because": redaction("$r", ALICE, 3, "$e") });
    let room = Room::with(&[
        text("$m", ALICE, 1, "hi"),
        edit("$e", ALICE, 2, "$m", "edited"),
        stripped,
    ]);
    assert!(room.item(&item_id("$e")).is_none());
    assert_eq!(room.message("$m").body, "hi");
}

fn stripped(event_type: &str, id: &str) -> Value {
    let mut stripped = event(event_type, id, ALICE, 2, json!({}));
    stripped["unsigned"] = json!({ "redacted_because": redaction("$why", ALICE, 3, id) });
    stripped
}

/// The first the client hears of these is a page of history, redacted: what
/// they related to is gone, so it cannot hide them.
#[test]
fn a_stripped_event_of_unknown_relation_shows_as_deleted() {
    for event_type in [
        "org.matrix.msc3381.poll.response",
        "org.matrix.msc3381.poll.end",
        "m.call.invite",
        "org.example.custom",
        "m.room.redaction",
    ] {
        let room = Room::with(&[stripped(event_type, "$x")]);
        let shown = room.item(&item_id("$x"));
        assert!(
            shown.is_some_and(|item| matches!(item.content, ItemContent::Redacted(_))),
            "{event_type}"
        );
    }
}

#[test]
fn a_stripped_reaction_shows_nothing() {
    let room = Room::with(&[stripped("m.reaction", "$a")]);
    assert!(room.item(&item_id("$a")).is_none());
}

#[test]
fn a_stripped_aggregation_known_as_one_stays_hidden_in_any_order() {
    assert_any_order_reads_the_same(&[
        poll_start("$p", ALICE, 1, DISCLOSED, 1),
        vote("$v", BOB, 2, "$p", &["yes"]),
        stripped("org.matrix.msc3381.poll.response", "$v"),
        poll_end("$end", ALICE, 3, "$p"),
        stripped("org.matrix.msc3381.poll.end", "$end"),
    ]);
    let room = Room::with(&[
        poll_start("$p", ALICE, 1, DISCLOSED, 1),
        vote("$v", BOB, 2, "$p", &["yes"]),
        stripped("org.matrix.msc3381.poll.response", "$v"),
    ]);
    assert!(room.item(&item_id("$v")).is_none());
    assert_eq!(poll_of(&room, "$p").total_votes, Some(0));
}

#[test]
fn a_redaction_reaching_what_never_showed_adds_no_item() {
    let room = Room::with(&[
        event("m.call.invite", "$c", ALICE, 1, json!({})),
        redaction("$r", ALICE, 2, "$c"),
    ]);
    assert!(room.item(&item_id("$c")).is_none());
}

#[test]
fn a_stripped_redaction_that_still_names_its_target_shows_nothing() {
    let mut redacted = redaction("$r", ALICE, 2, "$m");
    redacted["unsigned"] = json!({ "redacted_because": redaction("$r2", ALICE, 3, "$r") });
    let room = Room::with(&[text("$m", ALICE, 1, "hi"), redacted]);
    assert!(room.item(&item_id("$r")).is_none());
}

#[test]
fn only_events_with_something_to_show_are_items() {
    let mut beacon = event("org.matrix.msc3672.beacon", "$b", ALICE, 2, json!({}));
    beacon["content"]["m.relates_to"] = json!({ "rel_type": "m.reference", "event_id": "$m" });
    let verification = message(
        "$v",
        ALICE,
        3,
        json!({
            "msgtype": "m.key.verification.request",
            "body": "wants to verify",
            "from_device": "DEVICE",
            "methods": ["m.sas.v1"],
            "to": BOB,
        }),
    );
    let room = Room::with(&[
        text("$m", ALICE, 1, "hi"),
        beacon,
        verification,
        redaction("$r", ALICE, 4, "$gone"),
        reaction("$a", ALICE, 5, "$m", "👍"),
    ]);
    for hidden in ["$b", "$v", "$r", "$a"] {
        assert!(room.item(&item_id(hidden)).is_none(), "{hidden}");
    }
}

#[test]
fn unknown_msgtypes_show_their_body_until_the_setting_hides_them() {
    let custom = message(
        "$m",
        ALICE,
        1,
        json!({ "msgtype": "org.example.weather", "body": "Sunny" }),
    );
    let mut room = Room::with(&[custom]);
    assert_eq!(room.message("$m").body, "Sunny");

    room.hide_unknown_msgtypes = true;
    assert!(room.item(&item_id("$m")).is_none());
}

#[test]
fn own_messages_are_never_highlighted_and_others_by_what_they_say_now() {
    use meteor_rules::highlights::PushEvaluator;
    use ruma::{owned_room_id, owned_user_id, push::PushConditionRoomCtx, push::Ruleset, uint};
    let me = owned_user_id!("@me:localhost");
    let push = PushEvaluator {
        ruleset: Ruleset::server_default(&me),
        room: PushConditionRoomCtx::new(
            owned_room_id!("!r:localhost"),
            uint!(3),
            me,
            "Me".to_owned(),
        ),
    };
    let mention = |id, sender, ts| {
        message(
            id,
            sender,
            ts,
            json!({ "msgtype": "m.text", "body": "hey", "m.mentions": { "user_ids": [ME] } }),
        )
    };
    let room = Room::with(&[
        mention("$other", ALICE, 1),
        mention("$own", ME, 2),
        mention("$edited", ALICE, 3),
        edit("$e", ALICE, 4, "$edited", "no mention any more"),
        mention("$deleted", ALICE, 5),
        redaction("$r", ALICE, 6, "$deleted"),
    ]);
    let ctx = crate::aggregator::RoomContext {
        push: Some(&push),
        ..room.context()
    };
    let highlighted = |id: &str| {
        room.aggregator
            .item(&item_id(id), &ctx)
            .is_some_and(|item| item.is_highlighted)
    };
    assert!(highlighted("$other"));
    assert!(!highlighted("$own"));
    assert!(!highlighted("$edited"));
    assert!(!highlighted("$deleted"));
    assert!(!room.message("$other").is_highlighted);
}

#[test]
fn an_invalid_end_is_ignored() {
    let room = Room::with(&[
        poll_start("$p", ALICE, 1, DISCLOSED, 1),
        poll_end("$end", MALLORY, 2, "$p"),
        vote("$v", BOB, 3, "$p", &["yes"]),
    ]);
    let poll = poll_of(&room, "$p");
    assert!(!poll.is_closed);
    assert_eq!(voters(&poll, "yes"), [BOB]);
}

#[test]
fn the_first_accepted_end_closes_the_poll_after_invalid_ones() {
    let room = Room::with(&[
        poll_start("$p", ALICE, 1, DISCLOSED, 1),
        vote("$v1", BOB, 2, "$p", &["yes"]),
        poll_end("$forged", MALLORY, 3, "$p"),
        vote("$v2", ME, 4, "$p", &["yes"]),
        poll_end("$end", MODERATOR, 5, "$p"),
        vote("$late", MALLORY, 6, "$p", &["yes"]),
    ]);
    let poll = poll_of(&room, "$p");
    assert!(poll.is_closed);
    assert_eq!(poll.total_votes, Some(2));
}

#[test]
fn without_power_levels_only_the_creator_can_end() {
    let mut room = Room::new();
    room.power_levels = None;
    room.apply(&poll_start("$p", ALICE, 1, DISCLOSED, 1));
    room.apply(&poll_end("$moderator", MODERATOR, 2, "$p"));
    assert!(!poll_of(&room, "$p").is_closed);

    room.apply(&poll_end("$creator", ALICE, 3, "$p"));
    assert!(poll_of(&room, "$p").is_closed);
}

#[test]
fn an_end_judged_without_power_levels_is_judged_again_with_them() {
    let mut room = Room::new();
    room.power_levels = None;
    room.apply(&poll_start("$p", ALICE, 1, DISCLOSED, 1));
    room.apply(&poll_end("$end", MODERATOR, 2, "$p"));
    assert!(!poll_of(&room, "$p").is_closed);

    let dirty = room.set_power_levels(crate::testing::power_levels());
    assert!(dirty.contains(&item_id("$p")));
    assert!(poll_of(&room, "$p").is_closed);
}

#[test]
fn a_first_verdict_outlives_a_demotion_when_power_levels_came_late() {
    let mut room = Room::new();
    room.power_levels = None;
    room.apply(&poll_start("$p", ALICE, 1, DISCLOSED, 1));
    room.apply(&poll_end("$end", MODERATOR, 2, "$p"));
    room.set_power_levels(crate::testing::power_levels());
    assert!(poll_of(&room, "$p").is_closed);

    let dirty = room.set_power_levels(power_levels_of(json!({})));
    assert!(dirty.is_empty());
    assert!(poll_of(&room, "$p").is_closed);
}

#[test]
fn reading_a_poll_judges_no_end() {
    let mut room = Room::new();
    room.power_levels = None;
    room.apply(&poll_start("$p", ALICE, 1, DISCLOSED, 1));
    room.apply(&poll_end("$end", MODERATOR, 2, "$p"));

    room.power_levels = Some(crate::testing::power_levels());
    assert!(!poll_of(&room, "$p").is_closed);
}

#[test]
fn a_first_refusal_outlives_a_promotion_when_power_levels_came_late() {
    let mut room = Room::new();
    room.power_levels = None;
    room.apply(&poll_start("$p", ALICE, 1, DISCLOSED, 1));
    room.apply(&poll_end("$end", MALLORY, 2, "$p"));
    room.set_power_levels(crate::testing::power_levels());
    assert!(!poll_of(&room, "$p").is_closed);

    room.set_power_levels(power_levels_of(json!({ "users": { MALLORY: 100 } })));
    assert!(!poll_of(&room, "$p").is_closed);
}

#[test]
fn ends_of_a_poll_not_seen_yet_wait_for_it() {
    let mut room = Room::with(&[poll_end("$end", MODERATOR, 2, "$p")]);
    assert!(room.set_power_levels(power_levels_of(json!({}))).is_empty());

    room.power_levels = Some(crate::testing::power_levels());
    let dirty = room.apply(&poll_start("$p", ALICE, 1, DISCLOSED, 1));
    assert!(dirty.contains(&item_id("$p")));
    assert!(poll_of(&room, "$p").is_closed);
}

#[test]
fn judging_ends_only_looks_at_ends() {
    let mut room = Room::with(&[
        text("$m", ALICE, 1, "hi"),
        poll_start("$p", ALICE, 1, DISCLOSED, 1),
    ]);
    for index in 0..5_000 {
        room.apply(&reaction(&format!("$a{index}"), BOB, 2, "$m", "👍"));
        room.apply(&vote(&format!("$v{index}"), BOB, 2, "$p", &["yes"]));
    }
    assert_eq!(room.aggregator.ends_judged, 0);

    for index in 0..3 {
        room.apply(&poll_end(&format!("$end{index}"), ALICE, 3, "$p"));
        room.apply(&vote(&format!("$late{index}"), BOB, 4, "$p", &["no"]));
    }
    assert_eq!(room.aggregator.ends_judged, 3);
}

#[test]
fn an_accepted_end_stays_after_the_moderator_is_demoted() {
    let mut room = Room::with(&[
        poll_start("$p", ALICE, 1, DISCLOSED, 1),
        poll_end("$end", MODERATOR, 2, "$p"),
    ]);
    assert!(poll_of(&room, "$p").is_closed);

    room.power_levels = Some(power_levels_of(json!({})));
    room.apply(&vote("$v", BOB, 3, "$p", &["yes"]));
    assert!(poll_of(&room, "$p").is_closed);
}

#[test]
fn a_refused_end_stays_refused_after_the_sender_is_promoted() {
    let mut room = Room::with(&[
        poll_start("$p", ALICE, 1, DISCLOSED, 1),
        poll_end("$end", MALLORY, 2, "$p"),
    ]);
    room.power_levels = Some(power_levels_of(json!({ "users": { MALLORY: 100 } })));
    assert!(!poll_of(&room, "$p").is_closed);
}

#[test]
fn an_end_that_came_before_its_poll_is_judged_with_the_poll() {
    let mut room = Room::with(&[poll_end("$end", MODERATOR, 2, "$p")]);
    room.apply(&poll_start("$p", ALICE, 1, DISCLOSED, 1));
    room.power_levels = Some(power_levels_of(json!({})));
    assert!(poll_of(&room, "$p").is_closed);
}

#[test]
fn a_redacted_end_reopens_the_poll_and_its_votes_count_again() {
    let mut room = Room::with(&[
        poll_start("$p", ALICE, 1, DISCLOSED, 1),
        poll_end("$end", ALICE, 2, "$p"),
        vote("$v", BOB, 3, "$p", &["yes"]),
    ]);
    assert_eq!(poll_of(&room, "$p").total_votes, Some(0));

    let dirty = room.apply(&redaction("$r", ALICE, 4, "$end"));
    assert!(dirty.contains(&item_id("$p")));
    let poll = poll_of(&room, "$p");
    assert!(!poll.is_closed);
    assert_eq!(poll.total_votes, Some(1));
}

#[test]
fn a_later_end_closes_the_poll_once_the_earlier_one_is_redacted() {
    let room = Room::with(&[
        poll_start("$p", ALICE, 1, DISCLOSED, 1),
        poll_end("$first", ALICE, 2, "$p"),
        vote("$v", BOB, 3, "$p", &["yes"]),
        poll_end("$second", ALICE, 4, "$p"),
        redaction("$r", ALICE, 5, "$first"),
    ]);
    let poll = poll_of(&room, "$p");
    assert!(poll.is_closed);
    assert_eq!(poll.total_votes, Some(1));
}

#[test]
fn a_redacted_vote_falls_back_to_the_voters_vote_before_it() {
    let room = Room::with(&[
        poll_start("$p", ALICE, 1, DISCLOSED, 1),
        vote("$v1", BOB, 2, "$p", &["yes"]),
        vote("$v2", BOB, 3, "$p", &["no"]),
        redaction("$r", BOB, 4, "$v2"),
    ]);
    assert_eq!(voters(&poll_of(&room, "$p"), "yes"), [BOB]);
}

#[test]
fn what_relates_to_a_vote_is_no_vote_of_the_poll() {
    let room = Room::with(&[
        poll_start("$p", ALICE, 1, DISCLOSED, 1),
        vote("$v1", BOB, 2, "$p", &["yes"]),
        vote("$v2", ME, 3, "$v1", &["yes"]),
    ]);
    assert_eq!(poll_of(&room, "$p").total_votes, Some(1));
}

#[test]
fn only_the_latest_response_counts_cut_to_max_selections() {
    let room = Room::with(&[
        poll_start("$p", ALICE, 1, DISCLOSED, 1),
        vote("$v1", BOB, 2, "$p", &["yes"]),
        vote("$v2", BOB, 3, "$p", &["no", "yes"]),
    ]);
    let poll = poll_of(&room, "$p");
    assert_eq!(voters(&poll, "no"), [BOB]);
    assert!(voters(&poll, "yes").is_empty());
}

#[test]
fn an_empty_response_withdraws_the_vote() {
    let room = Room::with(&[
        poll_start("$p", ALICE, 1, DISCLOSED, 1),
        vote("$v1", BOB, 2, "$p", &["yes"]),
        vote("$v2", BOB, 3, "$p", &[]),
    ]);
    let poll = poll_of(&room, "$p");
    assert_eq!(poll.total_votes, Some(0));
    assert!(!poll.has_votes);
}

#[test]
fn total_votes_counts_voters_not_selections() {
    let room = Room::with(&[
        poll_start("$p", ALICE, 1, DISCLOSED, 2),
        vote("$v", BOB, 2, "$p", &["yes", "no"]),
    ]);
    assert_eq!(poll_of(&room, "$p").total_votes, Some(1));
}

#[test]
fn a_hidden_poll_only_tells_whether_anyone_voted_and_the_own_choice() {
    let room = Room::with(&[
        poll_start("$p", ALICE, 1, UNDISCLOSED, 1),
        vote("$v1", BOB, 2, "$p", &["yes"]),
        vote("$v2", ME, 3, "$p", &["no"]),
    ]);
    let poll = poll_of(&room, "$p");
    assert!(poll.has_votes);
    assert_eq!(poll.total_votes, None);
    assert!(!poll.results_visible);
    for answer in &poll.answers {
        assert_eq!(answer.vote_count, None);
        assert!(answer.voters.is_empty());
        assert_eq!(answer.is_selected, answer.id == "no");
    }
}

#[test]
fn an_undisclosed_poll_names_its_voters_once_ended_own_first() {
    let room = Room::with(&[
        poll_start("$p", ALICE, 1, UNDISCLOSED, 1),
        vote("$v1", BOB, 2, "$p", &["yes"]),
        vote("$v2", ME, 3, "$p", &["yes"]),
        poll_end("$end", ALICE, 4, "$p"),
    ]);
    let poll = poll_of(&room, "$p");
    assert!(poll.results_visible);
    assert_eq!(voters(&poll, "yes"), [ME, BOB]);
}

#[test]
fn an_unknown_kind_shows_its_results_once_ended() {
    let open = [
        poll_start("$p", ALICE, 1, "org.example.kind", 1),
        vote("$v", BOB, 2, "$p", &["yes"]),
    ];
    assert!(!poll_of(&Room::with(&open), "$p").results_visible);
    let mut room = Room::with(&open);
    room.apply(&poll_end("$end", ALICE, 3, "$p"));
    assert!(poll_of(&room, "$p").results_visible);
}

#[test]
fn only_an_own_open_poll_without_votes_is_editable() {
    let own = poll_start("$p", ME, 1, DISCLOSED, 1);
    assert!(
        Room::with(std::slice::from_ref(&own))
            .message("$p")
            .can_edit
    );
    let voted = [own.clone(), vote("$v", BOB, 2, "$p", &["yes"])];
    assert!(!Room::with(&voted).message("$p").can_edit);
    let ended = [own, poll_end("$end", ME, 2, "$p")];
    assert!(!Room::with(&ended).message("$p").can_edit);
    let others = poll_start("$p", ALICE, 1, DISCLOSED, 1);
    assert!(!Room::with(&[others]).message("$p").can_edit);
}

#[test]
fn an_edit_sent_before_the_end_applies_even_when_it_arrives_after_it() {
    let room = Room::with(&[
        poll_start("$p", ALICE, 1, DISCLOSED, 1),
        poll_end("$end", ALICE, 3, "$p"),
        poll_edit("$e", ALICE, 2, "$p", "Dinner?"),
    ]);
    let shown = room.message("$p");
    assert_eq!(shown.body, "Dinner?");
    assert!(shown.is_edited);
}

#[test]
fn a_poll_edit_after_the_end_or_by_someone_else_is_ignored() {
    let room = Room::with(&[
        poll_start("$p", ALICE, 1, DISCLOSED, 1),
        poll_edit("$forged", MALLORY, 2, "$p", "Forged?"),
        poll_end("$end", ALICE, 3, "$p"),
        poll_edit("$late", ALICE, 4, "$p", "Too late?"),
    ]);
    let shown = room.message("$p");
    assert_eq!(shown.body, "Lunch?");
    assert!(!shown.is_edited);
    assert!(room.item(&item_id("$late")).is_none());
}

fn local_text(transaction_id: &str, body: &str) -> LocalEvent {
    LocalEvent {
        transaction_id: txn(transaction_id),
        sender: user(ME).to_owned(),
        event_type: "m.room.message".to_owned(),
        content: json!({ "msgtype": "m.text", "body": body }),
        timestamp: ts(1),
        send_state: LocalSendState::Queued,
    }
}

fn own_echo(id: &str, transaction_id: &str, body: &str) -> Value {
    let mut echo = text(id, ME, 2, body);
    echo["unsigned"] = json!({ "transaction_id": transaction_id });
    echo
}

fn local_id(transaction_id: &str) -> ItemId {
    ItemId::Local(txn(transaction_id))
}

#[test]
fn a_local_echo_keeps_its_message_id_through_its_remote_echo() {
    let mut room = Room::new();
    room.aggregator.set_local_event(local_text("t1", "hi"));
    let Some(local) = room.projected(&local_id("t1")) else {
        panic!("the row shows");
    };
    assert_eq!(local.id, "t1");
    assert_eq!(local.event_id, None);
    assert_eq!(local.transaction_id.as_deref(), Some("t1"));
    assert_eq!(local.send_state, Some(ChatMessageSendState::Sending));
    assert!(!local.can_delete);

    let dirty = room.apply(&own_echo("$m", "t1", "hi"));
    assert!(dirty.contains(&local_id("t1")));
    assert!(room.item(&local_id("t1")).is_none());
    let remote = room.message("$m");
    assert_eq!(remote.id, "t1");
    assert_eq!(remote.send_state, None);
    assert_eq!(remote.transaction_id, None);
}

#[test]
fn a_row_is_settled_once_its_event_is_there_and_not_when_it_went_out() {
    let mut room = Room::new();
    room.aggregator.set_local_event(local_text("t1", "hi"));
    room.aggregator
        .mark_sent(txn("t1"), crate::testing::event_id("$m"));
    assert_eq!(room.aggregator.settled_as(&txn("t1")), None);

    room.apply(&text("$m", ME, 2, "hi"));

    let settled = room.aggregator.settled_as(&txn("t1"));
    assert_eq!(settled, Some(&crate::testing::event_id("$m")));
}

#[test]
fn a_transaction_a_server_made_two_events_of_names_only_the_first() {
    let mut room = Room::new();
    room.aggregator.set_local_event(local_text("t1", "hi"));
    room.apply(&own_echo("$first", "t1", "hi"));
    room.apply(&own_echo("$second", "t1", "hi"));

    assert_eq!(room.message("$first").id, "t1");
    assert_eq!(room.message("$second").id, "$second");
}

#[test]
fn a_transaction_keeps_one_name_when_another_event_beats_the_one_it_went_out_as() {
    let mut room = Room::new();
    room.aggregator.set_local_event(local_text("t1", "hi"));
    room.aggregator
        .mark_sent(txn("t1"), crate::testing::event_id("$sent"));
    room.apply(&own_echo("$other", "t1", "hi"));
    room.apply(&text("$sent", ME, 2, "hi"));

    assert_eq!(room.message("$other").id, "t1");
    assert_eq!(room.message("$sent").id, "$sent");
}

#[test]
fn a_late_send_queue_update_does_not_bring_a_local_echo_back() {
    let mut room = Room::with(&[own_echo("$m", "t1", "hi")]);
    let dirty = room.aggregator.set_local_event(local_text("t1", "hi"));
    assert!(dirty.is_empty());
    assert!(room.item(&local_id("t1")).is_none());
}

#[test]
fn a_sent_local_echo_can_be_acted_on_like_its_event() {
    let mut room = Room::new();
    room.aggregator.set_local_event(LocalEvent {
        send_state: LocalSendState::Sent(crate::testing::event_id("$m")),
        ..local_text("t1", "hi")
    });
    let Some(sent) = room.projected(&local_id("t1")) else {
        panic!("the row shows");
    };
    assert_eq!(sent.event_id.as_deref(), Some("$m"));
    assert_eq!(sent.send_state, None);
    assert!(sent.can_delete);
}

#[test]
fn a_failed_row_reads_as_failed_and_goes_when_removed() {
    let mut room = Room::new();
    room.aggregator.set_local_event(LocalEvent {
        send_state: LocalSendState::Failed(None),
        ..local_text("t1", "hi")
    });
    assert_eq!(
        room.projected(&local_id("t1"))
            .and_then(|message| message.send_state),
        Some(ChatMessageSendState::Failed)
    );
    let dirty = room.aggregator.remove_local_event(&txn("t1"));
    assert!(dirty.contains(&local_id("t1")));
    assert!(room.item(&local_id("t1")).is_none());
}

#[test]
fn a_failed_row_says_why_it_was_held_back() {
    let failure = ChatSendFailureData::VerifiedIdentityChanged {
        users: vec![ChangedIdentityData {
            user_id: "@bob:localhost".to_owned(),
            display_name: "Bob".to_owned(),
        }],
    };
    let mut room = Room::new();
    room.aggregator.set_local_event(LocalEvent {
        send_state: LocalSendState::Failed(Some(failure.clone())),
        ..local_text("t1", "hi")
    });
    let Some(failed) = room.projected(&local_id("t1")) else {
        panic!("the row shows");
    };
    assert_eq!(failed.send_state, Some(ChatMessageSendState::Failed));
    assert_eq!(failed.send_failure, Some(failure));

    room.aggregator.set_local_event(local_text("t1", "hi"));
    let queued = room.projected(&local_id("t1"));
    assert_eq!(queued.and_then(|message| message.send_failure), None);
}

#[test]
fn a_local_echo_shows_the_spoiler_its_content_carries() {
    let mut room = Room::new();
    room.aggregator.set_local_event(LocalEvent {
        content: json!({
            "msgtype": "m.image",
            "body": "cat.png",
            "url": "mxc://localhost/cat",
            "page.codeberg.everypizza.msc4193.spoiler": true,
        }),
        ..local_text("t1", "")
    });
    assert!(
        room.projected(&local_id("t1"))
            .is_some_and(|message| message.content.spoiler().is_some())
    );
}

#[test]
fn a_local_edit_shows_at_once_and_its_echo_takes_over() {
    let mut room = Room::with(&[text("$m", ME, 1, "original")]);
    let dirty = room.aggregator.set_local_aggregation(
        item_id("$m"),
        txn("t1"),
        LocalAggregation::Edit {
            new_content: json!({ "msgtype": "m.text", "body": "edited" }),
            timestamp: ts(2),
        },
    );
    assert!(dirty.contains(&item_id("$m")));
    let shown = room.message("$m");
    assert_eq!(shown.body, "edited");
    assert!(shown.is_edited);
    assert_eq!(shown.latest_edit_event_id, None);

    let mut echo = edit("$e", ME, 3, "$m", "edited");
    echo["unsigned"] = json!({ "transaction_id": "t1" });
    let dirty = room.apply(&echo);
    assert!(dirty.contains(&item_id("$m")));
    assert_eq!(
        room.message("$m").latest_edit_event_id.as_deref(),
        Some("$e")
    );
}

#[test]
fn a_failed_local_edit_shows_on_its_message_until_it_goes_out_again() {
    let failure = ChatSendFailureData::VerifiedIdentityChanged {
        users: vec![ChangedIdentityData {
            user_id: "@bob:localhost".to_owned(),
            display_name: "Bob".to_owned(),
        }],
    };
    let mut room = Room::with(&[text("$m", ME, 1, "original")]);
    room.aggregator.set_local_aggregation(
        item_id("$m"),
        txn("t1"),
        LocalAggregation::Edit {
            new_content: json!({ "msgtype": "m.text", "body": "edited" }),
            timestamp: ts(2),
        },
    );
    assert_eq!(room.message("$m").failed_change, None);

    let failed = LocalSendState::Failed(Some(failure.clone()));
    let dirty = room.aggregator.mark_local_aggregation(&txn("t1"), &failed);
    assert!(dirty.contains(&item_id("$m")));
    let shown = room.message("$m");
    assert_eq!(
        shown.failed_change,
        Some(ChatFailedChangeData {
            transaction_id: "t1".to_owned(),
            failure: Some(failure),
        })
    );
    assert_eq!(shown.send_state, None);

    let dirty = room
        .aggregator
        .mark_local_aggregation(&txn("t1"), &LocalSendState::Queued);
    assert!(dirty.contains(&item_id("$m")));
    assert_eq!(room.message("$m").failed_change, None);

    room.aggregator.mark_local_aggregation(&txn("t1"), &failed);
    room.aggregator.remove_local_aggregation(&txn("t1"));
    assert_eq!(room.message("$m").failed_change, None);
    assert_eq!(room.message("$m").body, "original");
}

#[test]
fn a_cancelled_local_edit_leaves_the_message_as_it_was() {
    let mut room = Room::with(&[text("$m", ME, 1, "original")]);
    room.aggregator.set_local_aggregation(
        item_id("$m"),
        txn("t1"),
        LocalAggregation::Edit {
            new_content: json!({ "msgtype": "m.text", "body": "edited" }),
            timestamp: ts(2),
        },
    );
    let dirty = room.aggregator.remove_local_aggregation(&txn("t1"));
    assert!(dirty.contains(&item_id("$m")));
    assert_eq!(room.message("$m").body, "original");
}

#[test]
fn a_local_reaction_keeps_its_shortcode_and_counts_once_with_its_echo() {
    let key = "mxc://localhost/party";
    let mut room = Room::with(&[text("$m", ALICE, 1, "hi")]);
    room.aggregator.set_local_aggregation(
        item_id("$m"),
        txn("t1"),
        LocalAggregation::Reaction {
            key: key.to_owned(),
            shortcode: Some(":party:".to_owned()),
            timestamp: ts(2),
        },
    );
    let reactions = room.message("$m").reactions;
    assert_eq!(reactions[0].shortcode.as_deref(), Some(":party:"));
    assert!(reactions[0].is_me);

    let mut echo = reaction("$a", ME, 3, "$m", key);
    echo["unsigned"] = json!({ "transaction_id": "t1" });
    room.apply(&echo);
    assert_eq!(room.message("$m").reactions[0].count, 1);
}

#[test]
fn removing_an_own_reaction_hides_it_while_the_redaction_is_sent() {
    let mut room = Room::with(&[
        text("$m", ALICE, 1, "hi"),
        reaction("$a", ME, 2, "$m", "👍"),
    ]);
    room.aggregator
        .set_local_aggregation(item_id("$a"), txn("t1"), LocalAggregation::Redaction);
    assert!(room.message("$m").reactions.is_empty());

    room.aggregator.remove_local_aggregation(&txn("t1"));
    assert_eq!(room.message("$m").reactions.len(), 1);
}

#[test]
fn a_reaction_on_a_local_echo_follows_it_to_its_event() {
    let mut room = Room::new();
    room.aggregator.set_local_event(local_text("t1", "hi"));
    room.aggregator.set_local_aggregation(
        local_id("t1"),
        txn("t2"),
        LocalAggregation::Reaction {
            key: "👍".to_owned(),
            shortcode: None,
            timestamp: ts(2),
        },
    );
    let reacted = room.projected(&local_id("t1"));
    assert_eq!(reacted.map(|message| message.reactions.len()), Some(1));

    room.apply(&own_echo("$m", "t1", "hi"));
    assert_eq!(room.message("$m").reactions.len(), 1);
}

#[test]
fn an_own_end_closes_the_poll_while_sending_and_a_refused_one_leaves_it_open() {
    let mut room = Room::with(&[
        poll_start("$p", ME, 1, DISCLOSED, 1),
        vote("$v", BOB, 2, "$p", &["yes"]),
    ]);
    room.aggregator
        .set_local_aggregation(item_id("$p"), txn("t1"), LocalAggregation::PollEnd);
    let poll = poll_of(&room, "$p");
    assert!(poll.is_closed);
    assert_eq!(poll.total_votes, Some(1));

    room.aggregator.remove_local_aggregation(&txn("t1"));
    assert!(!poll_of(&room, "$p").is_closed);
}

#[test]
fn an_own_vote_counts_while_it_is_sent() {
    let mut room = Room::with(&[poll_start("$p", ALICE, 1, DISCLOSED, 1)]);
    room.aggregator.set_local_aggregation(
        item_id("$p"),
        txn("t1"),
        LocalAggregation::PollResponse {
            answers: vec!["yes".to_owned()],
            timestamp: ts(2),
        },
    );
    assert_eq!(voters(&poll_of(&room, "$p"), "yes"), [ME]);
}

fn local_vote(answers: &[&str], timestamp: u32) -> LocalAggregation {
    LocalAggregation::PollResponse {
        answers: answers.iter().map(|answer| (*answer).to_owned()).collect(),
        timestamp: ts(timestamp),
    }
}

fn own_choice(room: &Room, id: &str) -> Vec<String> {
    poll_of(room, id)
        .answers
        .into_iter()
        .filter(|answer| answer.is_selected)
        .map(|answer| answer.id)
        .collect()
}

fn multiple_choice_poll() -> Value {
    let mut poll = poll_start("$p", ALICE, 1, DISCLOSED, 3);
    poll["content"]["org.matrix.msc3381.poll.start"]["answers"] = json!([
        { "id": "a", "org.matrix.msc1767.text": "A" },
        { "id": "b", "org.matrix.msc1767.text": "B" },
        { "id": "c", "org.matrix.msc1767.text": "C" },
    ]);
    poll
}

#[test]
fn the_last_queued_vote_shows_however_often_the_earlier_ones_change_state() {
    let mut room = Room::with(&[multiple_choice_poll()]);
    room.aggregator
        .set_local_aggregation(item_id("$p"), txn("t1"), local_vote(&["a"], 2));
    room.aggregator
        .set_local_aggregation(item_id("$p"), txn("t2"), local_vote(&["a", "b"], 2));
    assert_eq!(own_choice(&room, "$p"), ["a", "b"]);

    room.aggregator
        .set_local_aggregation(item_id("$p"), txn("t1"), local_vote(&["a"], 2));
    assert_eq!(own_choice(&room, "$p"), ["a", "b"]);
}

/// This device's clock runs behind the server's, so every vote it sends
/// comes back stamped later than it was queued.
#[test]
fn a_vote_being_sent_shows_while_the_earlier_ones_come_back_from_a_server_ahead_in_time() {
    let mut room = Room::with(&[multiple_choice_poll()]);
    room.aggregator
        .set_local_aggregation(item_id("$p"), txn("t1"), local_vote(&["a"], 2));
    room.aggregator
        .set_local_aggregation(item_id("$p"), txn("t2"), local_vote(&["a", "b"], 3));
    room.aggregator
        .set_local_aggregation(item_id("$p"), txn("t3"), local_vote(&["b"], 4));
    assert_eq!(own_choice(&room, "$p"), ["b"]);

    let mut first = vote("$v1", ME, 100, "$p", &["a"]);
    first["unsigned"] = json!({ "transaction_id": "t1" });
    room.aggregator
        .mark_sent(txn("t1"), crate::testing::event_id("$v1"));
    room.apply(&first);
    assert_eq!(own_choice(&room, "$p"), ["b"]);

    let mut second = vote("$v2", ME, 101, "$p", &["a", "b"]);
    second["unsigned"] = json!({ "transaction_id": "t2" });
    room.aggregator
        .mark_sent(txn("t2"), crate::testing::event_id("$v2"));
    room.apply(&second);
    assert_eq!(own_choice(&room, "$p"), ["b"]);

    let mut third = vote("$v3", ME, 102, "$p", &["b"]);
    third["unsigned"] = json!({ "transaction_id": "t3" });
    room.aggregator
        .mark_sent(txn("t3"), crate::testing::event_id("$v3"));
    room.apply(&third);
    assert_eq!(own_choice(&room, "$p"), ["b"]);
}

#[test]
fn votes_coming_back_in_any_order_read_as_the_latest() {
    assert_any_order_reads_the_same(&[
        multiple_choice_poll(),
        vote("$v1", BOB, 2, "$p", &["a"]),
        vote("$v2", BOB, 3, "$p", &["a", "b"]),
        vote("$v3", BOB, 4, "$p", &["c"]),
        vote("$v4", ME, 5, "$p", &["a", "c"]),
    ]);
    let room = Room::with(&[
        multiple_choice_poll(),
        vote("$v3", BOB, 4, "$p", &["c"]),
        vote("$v2", BOB, 3, "$p", &["a", "b"]),
        vote("$v1", BOB, 2, "$p", &["a"]),
    ]);
    assert_eq!(voters(&poll_of(&room, "$p"), "c"), [BOB]);
    assert!(voters(&poll_of(&room, "$p"), "a").is_empty());
}

#[test]
fn a_failed_vote_neither_counts_nor_hides_the_received_one_and_still_shows_as_failed() {
    let mut room = Room::with(&[
        multiple_choice_poll(),
        vote("$v1", ME, 2, "$p", &["a", "b"]),
    ]);
    room.aggregator
        .set_local_aggregation(item_id("$p"), txn("t1"), local_vote(&["c"], 3));
    assert_eq!(own_choice(&room, "$p"), ["c"]);

    let failed = LocalSendState::Failed(None);
    room.aggregator.mark_local_aggregation(&txn("t1"), &failed);
    assert_eq!(own_choice(&room, "$p"), ["a", "b"]);
    assert_eq!(
        room.message("$p")
            .failed_change
            .map(|change| change.transaction_id),
        Some("t1".to_owned())
    );

    room.aggregator
        .mark_local_aggregation(&txn("t1"), &LocalSendState::Queued);
    assert_eq!(own_choice(&room, "$p"), ["c"]);
}

#[test]
fn a_failed_end_leaves_the_poll_open() {
    let mut room = Room::with(&[poll_start("$p", ME, 1, DISCLOSED, 1)]);
    room.aggregator
        .set_local_aggregation(item_id("$p"), txn("t1"), LocalAggregation::PollEnd);
    assert!(poll_of(&room, "$p").is_closed);

    room.aggregator
        .mark_local_aggregation(&txn("t1"), &LocalSendState::Failed(None));
    assert!(!poll_of(&room, "$p").is_closed);
    assert!(room.message("$p").failed_change.is_some());
}

#[test]
fn a_vote_sent_after_a_failed_one_shows_once_it_came_back() {
    let mut room = Room::with(&[multiple_choice_poll()]);
    room.aggregator
        .set_local_aggregation(item_id("$p"), txn("t1"), local_vote(&["a"], 2));
    room.aggregator
        .mark_local_aggregation(&txn("t1"), &LocalSendState::Failed(None));
    room.aggregator
        .set_local_aggregation(item_id("$p"), txn("t2"), local_vote(&["b", "c"], 3));
    assert_eq!(own_choice(&room, "$p"), ["b", "c"]);

    let mut second = vote("$v2", ME, 10, "$p", &["b", "c"]);
    second["unsigned"] = json!({ "transaction_id": "t2" });
    room.aggregator
        .mark_sent(txn("t2"), crate::testing::event_id("$v2"));
    room.apply(&second);
    assert_eq!(own_choice(&room, "$p"), ["b", "c"]);
}

#[test]
fn of_two_votes_in_the_same_millisecond_the_one_with_the_greater_id_counts() {
    assert_any_order_reads_the_same(&[
        multiple_choice_poll(),
        vote("$v1", BOB, 2, "$p", &["a"]),
        vote("$v2", BOB, 2, "$p", &["b"]),
    ]);
    let room = Room::with(&[
        multiple_choice_poll(),
        vote("$v2", BOB, 2, "$p", &["b"]),
        vote("$v1", BOB, 2, "$p", &["a"]),
    ]);
    assert_eq!(voters(&poll_of(&room, "$p"), "b"), [BOB]);
    assert!(voters(&poll_of(&room, "$p"), "a").is_empty());
}

#[test]
fn a_local_edit_of_a_poll_shows_at_once() {
    let mut room = Room::with(&[poll_start("$p", ME, 1, DISCLOSED, 1)]);
    let edited = poll_edit("$x", ME, 2, "$p", "Dinner?");
    room.aggregator.set_local_aggregation(
        item_id("$p"),
        txn("t1"),
        LocalAggregation::Edit {
            new_content: edited["content"]["m.new_content"].clone(),
            timestamp: ts(2),
        },
    );
    assert_eq!(room.message("$p").body, "Dinner?");
}

/// One step of what a room goes through.
#[derive(Clone)]
enum Step {
    Apply(Value),
    LocalEvent(LocalSendState),
    Aggregate(ItemId, &'static str, LocalAggregation),
    Remove(&'static str),
    Sent(&'static str, &'static str),
}

impl Step {
    fn run(&self, room: &mut Room) -> DirtySet {
        match self {
            Self::Apply(event) => room.apply(event),
            Self::LocalEvent(send_state) => room.aggregator.set_local_event(LocalEvent {
                send_state: send_state.clone(),
                ..local_text("t1", "hi")
            }),
            Self::Aggregate(target, transaction_id, aggregation) => room
                .aggregator
                .set_local_aggregation(target.clone(), txn(transaction_id), aggregation.clone()),
            Self::Remove(transaction_id) => room
                .aggregator
                .remove_local_aggregation(&txn(transaction_id)),
            Self::Sent(transaction_id, id) => room
                .aggregator
                .mark_sent(txn(transaction_id), crate::testing::event_id(id)),
        }
    }
}

/// Runs `steps` in every order, and only asks of each that it reports what it
/// changed: local steps depend on their order by nature.
fn assert_every_change_is_reported(steps: &[Step]) {
    for_each_permutation(steps.len(), |order| {
        let mut room = Room::new();
        let mut shown = room.rendered();
        for index in order {
            let dirty = steps[*index].run(&mut room);
            let now = room.rendered();
            assert_only_dirty_items_changed(&shown, &now, &dirty, order);
            shown = now;
        }
    });
}

fn local_reaction(key: &str) -> LocalAggregation {
    LocalAggregation::Reaction {
        key: key.to_owned(),
        shortcode: None,
        timestamp: ts(5),
    }
}

fn unusable_stripped_copy(mut event: Value) -> Value {
    event["content"] = json!({});
    event["unsigned"] = json!({ "redacted_because": { "unexpected": true } });
    event
}

#[test]
fn undoing_a_reaction_locally_reports_the_message() {
    let mut room = Room::with(&[
        text("$m", ALICE, 1, "hi"),
        reaction("$a", ME, 2, "$m", "👍"),
    ]);
    let dirty = room.aggregator.set_local_aggregation(
        item_id("$a"),
        txn("t1"),
        LocalAggregation::Redaction,
    );
    assert!(dirty.contains(&item_id("$m")));
    let dirty = room.aggregator.remove_local_aggregation(&txn("t1"));
    assert!(dirty.contains(&item_id("$m")));
}

#[test]
fn local_redactions_of_aggregations_report_what_they_aggregate_onto() {
    assert_every_change_is_reported(&[
        Step::Apply(text("$m", ME, 1, "hi")),
        Step::Apply(reaction("$a", ME, 2, "$m", "👍")),
        Step::Apply(edit("$e", ME, 3, "$m", "edited")),
        Step::Aggregate(item_id("$a"), "t1", LocalAggregation::Redaction),
        Step::Aggregate(item_id("$e"), "t2", LocalAggregation::Redaction),
        Step::Remove("t1"),
        Step::Remove("t2"),
    ]);
}

#[test]
fn local_redactions_of_poll_relations_report_the_poll() {
    assert_every_change_is_reported(&[
        Step::Apply(poll_start("$p", ME, 1, DISCLOSED, 1)),
        Step::Apply(vote("$v", ME, 2, "$p", &["yes"])),
        Step::Apply(poll_end("$end", ME, 3, "$p")),
        Step::Aggregate(item_id("$v"), "t1", LocalAggregation::Redaction),
        Step::Aggregate(item_id("$end"), "t2", LocalAggregation::Redaction),
        Step::Remove("t1"),
        Step::Remove("t2"),
    ]);
}

#[test]
fn copies_replacing_each_other_report_what_they_relate_to() {
    assert_every_change_is_reported(&[
        Step::Apply(text("$m", ALICE, 1, "hi")),
        Step::Apply(reaction("$a", BOB, 2, "$m", "👍")),
        Step::Apply(unusable_stripped_copy(reaction("$a", BOB, 2, "$m", "👍"))),
        Step::Apply(edit("$e", ALICE, 3, "$m", "edited")),
        Step::Apply(unusable_stripped_copy(edit("$e", ALICE, 3, "$m", "edited"))),
    ]);
    assert_every_change_is_reported(&[
        Step::Apply(poll_start("$p", ALICE, 1, DISCLOSED, 1)),
        Step::Apply(poll_end("$end", ALICE, 3, "$p")),
        Step::Apply(unusable_stripped_copy(poll_end("$end", ALICE, 3, "$p"))),
        Step::Apply(vote("$v", BOB, 2, "$p", &["yes"])),
        Step::Apply(unusable_stripped_copy(vote("$v", BOB, 2, "$p", &["yes"]))),
    ]);
}

#[test]
fn a_new_copy_of_a_redaction_reports_what_it_took_away() {
    let mut stripped = event("m.room.redaction", "$r", MODERATOR, 2, json!({}));
    stripped["unsigned"] = json!({ "redacted_because": redaction("$r2", ALICE, 3, "$r") });
    assert_every_change_is_reported(&[
        Step::Apply(text("$m", ALICE, 1, "hi")),
        Step::Apply(redaction("$r", MODERATOR, 2, "$m")),
        Step::Apply(stripped),
    ]);
}

#[test]
fn echoes_report_every_change_in_any_order() {
    assert_every_change_is_reported(&[
        Step::LocalEvent(LocalSendState::Queued),
        Step::Sent("t1", "$m"),
        Step::Apply(text("$m", ME, 2, "hi")),
        Step::Apply(own_echo("$m", "t1", "hi")),
        Step::Aggregate(local_id("t1"), "t2", local_reaction("👍")),
        Step::Apply(reaction("$a", BOB, 3, "$m", "🎉")),
    ]);
}

#[test]
fn local_aggregations_settling_report_their_target_in_any_order() {
    let mut echo = reaction("$a", ME, 3, "$m", "👍");
    echo["unsigned"] = json!({ "transaction_id": "t1" });
    assert_every_change_is_reported(&[
        Step::Apply(text("$m", ALICE, 1, "hi")),
        Step::Aggregate(item_id("$m"), "t1", local_reaction("👍")),
        Step::Sent("t1", "$a"),
        Step::Apply(reaction("$a", ME, 3, "$m", "👍")),
        Step::Apply(echo),
    ]);
}

fn sent_row(room: &mut Room) {
    room.aggregator.set_local_event(local_text("t1", "hi"));
    room.aggregator
        .mark_sent(txn("t1"), crate::testing::event_id("$m"));
}

#[test]
fn a_copy_without_the_transaction_id_replaces_a_sent_row() {
    let mut room = Room::new();
    sent_row(&mut room);
    let dirty = room.apply(&text("$m", ME, 2, "hi"));
    assert!(dirty.contains(&local_id("t1")));
    assert!(room.item(&local_id("t1")).is_none());
    assert_eq!(room.message("$m").id, "t1");
    assert_eq!(room.rendered().len(), 1);
}

#[test]
fn the_event_arriving_before_the_send_result_takes_over_then() {
    let mut room = Room::new();
    room.aggregator.set_local_event(local_text("t1", "hi"));
    room.apply(&text("$m", ME, 2, "hi"));
    assert_eq!(room.rendered().len(), 2);

    let dirty = room
        .aggregator
        .mark_sent(txn("t1"), crate::testing::event_id("$m"));
    assert!(dirty.contains(&local_id("t1")));
    assert!(dirty.contains(&item_id("$m")));
    assert_eq!(room.rendered().len(), 1);
    assert_eq!(room.message("$m").id, "t1");
}

#[test]
fn a_sent_update_of_the_row_settles_like_the_send_result() {
    let mut room = Room::new();
    room.aggregator.set_local_event(local_text("t1", "hi"));
    room.apply(&text("$m", ME, 2, "hi"));
    room.aggregator.set_local_event(LocalEvent {
        send_state: LocalSendState::Sent(crate::testing::event_id("$m")),
        ..local_text("t1", "hi")
    });
    assert!(room.item(&local_id("t1")).is_none());
    assert_eq!(room.message("$m").id, "t1");
}

#[test]
fn the_message_id_survives_copies_with_and_without_the_transaction_id() {
    let mut room = Room::new();
    room.aggregator.set_local_event(local_text("t1", "hi"));
    room.apply(&own_echo("$m", "t1", "hi"));
    assert_eq!(room.message("$m").id, "t1");

    room.apply(&text("$m", ME, 2, "hi"));
    assert_eq!(room.message("$m").id, "t1");
    room.apply_stored(stored_as(&text("$m", ME, 2, "hi"), Encryption::Decrypted));
    assert_eq!(room.message("$m").id, "t1");
    let mut stripped = message("$m", ME, 2, json!({}));
    stripped["unsigned"] = json!({ "redacted_because": redaction("$r", ME, 3, "$m") });
    room.apply(&stripped);
    assert_eq!(room.message("$m").id, "t1");
}

#[test]
fn an_event_shown_under_its_own_id_keeps_it() {
    let mut room = Room::with(&[text("$m", ME, 2, "hi")]);
    room.apply(&own_echo("$m", "t1", "hi"));
    assert_eq!(room.message("$m").id, "$m");

    let dirty = room.aggregator.set_local_event(local_text("t1", "hi"));
    assert!(dirty.is_empty());
    assert_eq!(room.rendered().len(), 1);
}

#[test]
fn a_late_sent_update_does_not_rename_an_event_nor_bring_a_row_back() {
    let mut room = Room::with(&[text("$m", ME, 2, "hi")]);
    room.aggregator.set_local_event(LocalEvent {
        send_state: LocalSendState::Sent(crate::testing::event_id("$m")),
        ..local_text("t1", "hi")
    });
    assert_eq!(room.message("$m").id, "$m");
    assert_eq!(room.rendered().len(), 1);
}

#[test]
fn a_reaction_on_a_sent_row_stays_on_it_until_the_event_is_back() {
    let mut room = Room::new();
    sent_row(&mut room);
    room.aggregator
        .set_local_aggregation(local_id("t1"), txn("t2"), local_reaction("👍"));
    let reacted = room.projected(&local_id("t1"));
    assert_eq!(reacted.map(|message| message.reactions.len()), Some(1));

    room.apply(&text("$m", ME, 2, "hi"));
    assert_eq!(room.message("$m").reactions.len(), 1);
}

#[test]
fn a_local_reaction_stays_until_its_event_is_back_with_or_without_the_transaction_id() {
    let mut room = Room::with(&[text("$m", ALICE, 1, "hi")]);
    room.aggregator
        .set_local_aggregation(item_id("$m"), txn("t1"), local_reaction("👍"));
    room.aggregator
        .mark_sent(txn("t1"), crate::testing::event_id("$a"));
    assert_eq!(room.message("$m").reactions.len(), 1);

    room.apply(&reaction("$a", ME, 3, "$m", "👍"));
    let reactions = room.message("$m").reactions;
    assert_eq!(reactions.len(), 1);
    assert_eq!(reactions[0].count, 1);
}

#[test]
fn every_item_is_listed_for_a_change_of_the_room() {
    let mut room = Room::with(&[text("$m", ALICE, 1, "hi")]);
    room.aggregator.set_local_event(local_text("t1", "hi"));
    let ids = room.aggregator.item_ids().collect::<BTreeSet<_>>();
    assert_eq!(ids, BTreeSet::from([item_id("$m"), local_id("t1")]));
}

#[test]
fn a_notice_stays_a_notice_through_an_edit_that_says_so() {
    let mut notice_edit = edit("$e", ALICE, 2, "$m", "x");
    notice_edit["content"]["m.new_content"]["msgtype"] = json!("m.notice");
    let room = Room::with(&[
        message(
            "$m",
            ALICE,
            1,
            json!({ "msgtype": "m.notice", "body": "n" }),
        ),
        notice_edit,
    ]);
    assert!(room.message("$m").content == MessageContent::Notice);
}

fn ignoring(room: &mut Room, user_id: &str) {
    room.ignored.insert(user(user_id).to_owned());
}

#[test]
fn state_stays_when_its_sender_is_ignored() {
    let mut topic = event("m.room.topic", "$topic", ALICE, 1, json!({ "topic": "t" }));
    topic["state_key"] = json!("");
    let mut room = Room::with(&[topic, text("$text", ALICE, 2, "hello")]);
    ignoring(&mut room, ALICE);

    assert!(room.item(&item_id("$text")).is_none());
    assert!(room.item(&item_id("$topic")).is_some());
}

#[test]
fn the_vote_of_someone_ignored_does_not_count() {
    let mut room = Room::with(&[
        poll_start("$p", ALICE, 1, DISCLOSED, 1),
        vote("$bob", BOB, 2, "$p", &["yes"]),
        vote("$me", ME, 3, "$p", &["yes"]),
    ]);
    assert_eq!(voters(&poll_of(&room, "$p"), "yes").len(), 2);

    ignoring(&mut room, BOB);

    assert_eq!(voters(&poll_of(&room, "$p"), "yes"), [ME]);
}
