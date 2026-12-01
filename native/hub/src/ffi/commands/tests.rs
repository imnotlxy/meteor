use super::{COMMANDS, Call, dispatch, spec};
use crate::ffi::accounts::manager;
use meteor_dart_gen::rust::Ty;
use meteor_dart_gen::sample::UNKNOWN_KEY;
use meteor_dart_gen::{Externals, Surface};
use meteor_dto::{AccountId, ErrorCode};
use meteor_net::RetryWatch;
use std::collections::BTreeSet;
use std::error::Error;
use std::path::Path;

fn call<'a>(name: &'a str, args: &'a str, payload: Vec<u8>) -> Call<'a> {
    Call {
        name,
        args,
        payload,
        manager: manager(),
        // An account nobody has let go of anything, unlike none at all.
        issued: manager().issue(Some(&AccountId::new("nobody"))),
        retries: RetryWatch::default(),
        push_rule_turn: None,
    }
}

#[test]
fn every_command_is_listed_once() {
    let mut names: Vec<_> = COMMANDS.iter().map(|spec| spec.name).collect();
    names.sort_unstable();
    let listed = names.len();
    names.dedup();
    assert_eq!(names.len(), listed);
}

/// What a hot restart ends has to be what a page can cancel.
#[test]
fn what_ends_with_its_isolate_is_what_the_table_says() {
    let ending: Vec<_> = COMMANDS
        .iter()
        .filter(|spec| spec.ends_with_its_page)
        .map(|spec| spec.name)
        .collect();
    assert_eq!(
        ending,
        [
            "discover_rooms",
            "search_direct_chat_users",
            "set_room_priority",
            "set_room_favourite_orders",
            "set_room_folders",
            "save_room_folder",
            "delete_room_folder",
        ]
    );
    assert!(super::ends_with_its_isolate("discover_rooms"));
    assert!(!super::ends_with_its_isolate("room_members"));
    assert!(!super::ends_with_its_isolate("no_such_command"));
}

#[test]
fn what_lets_go_and_what_writes_push_rules_is_what_the_table_says() {
    let named = |holds: fn(&super::Spec) -> bool| -> Vec<_> {
        let rows = COMMANDS.iter().filter(|spec| holds(spec));
        rows.map(|spec| spec.name).collect()
    };
    assert_eq!(
        named(|spec| spec.releases),
        [
            "close_space_room_list",
            "timeline_close",
            "thread_timeline_close",
            "focused_timeline_close",
            "cancel_identity_reset",
            "message_media_file_release",
            "message_search_cancel",
        ]
    );
    assert_eq!(
        named(|spec| spec.writes_push_rules),
        ["set_default_notification_mode", "set_notification_switch"]
    );
}

#[tokio::test(crate = "meteor_net::testing::scoped")]
async fn a_command_the_table_lacks_fails_with_a_typed_code() {
    let code = dispatch(call("no_such_command", "{}", Vec::new()))
        .await
        .err()
        .map(|error| error.code);
    assert_eq!(code, Some(ErrorCode::NotPorted));
    assert!(spec("no_such_command").is_none());
}

/// Before anything else, so that no command drops what Dart meant it to do.
#[tokio::test(crate = "meteor_net::testing::scoped")]
async fn every_command_refuses_an_argument_it_does_not_know() {
    for spec in COMMANDS {
        let unknown = r#"{"noSuchArgument":1}"#;
        let answer = dispatch(call(spec.name, unknown, Vec::new())).await;
        let error = answer.err();
        assert_eq!(
            error.as_ref().map(|error| error.code),
            Some(ErrorCode::Invalid),
            "{}: {error:?}",
            spec.name
        );
        // Arguments that flatten others are read to their end first, which
        // then lacks what the command requires.
        let message = error.map(|error| error.message).unwrap_or_default();
        let names_it = message.contains("unknown field `noSuchArgument`");
        assert!(
            names_it || message.contains("missing field"),
            "{}: {message}",
            spec.name
        );
    }
}

/// What Rust also stores, and reads back from what a newer version of the app
/// may have written: these take what they do not know.
const STORED_TOO: &[&str] = &[
    "ComposerDraftData",
    "ComposerDraftTargetData",
    "ImagePackImageData",
];

/// `deny_unknown_fields` says less than it seems to: serde passes over what
/// is beside the tag of a variant without fields, for one. So this reads
/// arguments made up from what the generator knows of each command's type,
/// every variant of every enum in them at least once, with a key nothing
/// knows in each of their objects in turn.
#[test]
fn every_object_of_a_command_s_arguments_refuses_a_key_it_does_not_know()
-> Result<(), Box<dyn Error>> {
    let checkout = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    let surface = Surface::read(&checkout, Externals::Kept)?;
    assert_eq!(surface.commands.len(), COMMANDS.len());
    let mut accepted = BTreeSet::new();
    let mut wrongly_read = Vec::new();
    let mut read = 0;
    for command in &surface.commands {
        let Some(spec) = spec(&command.name) else {
            return Err(format!("{} is not in the table", command.name).into());
        };
        let Some(args) = &command.args else {
            assert!((spec.reads)("{}").is_ok(), "{}", command.name);
            let unknown = format!(r#"{{"{UNKNOWN_KEY}":1}}"#);
            assert!((spec.reads)(&unknown).is_err(), "{}", command.name);
            continue;
        };
        let args = Ty::Named(args.clone());
        for pick in 0..surface.picks_of(&args)? {
            let sample = surface.sample(&args, pick)?;
            let outcome = (spec.reads)(&sample.to_string());
            assert!(outcome.is_ok(), "{}: {sample}: {outcome:?}", command.name);
            for changed in surface.samples_with_an_unknown_key(&args, pick)? {
                let outcome = (spec.reads)(&changed.value.to_string());
                if STORED_TOO.contains(&changed.of.as_str()) {
                    assert!(outcome.is_ok(), "{}: {outcome:?}", command.name);
                    accepted.insert(changed.of);
                } else if outcome.is_ok() {
                    wrongly_read.push(format!("{}: {}", command.name, changed.value));
                }
                read += 1;
            }
        }
    }
    assert_eq!(wrongly_read, Vec::<String>::new());
    assert!(read > COMMANDS.len(), "{read}");
    let accepted: Vec<_> = accepted.iter().map(String::as_str).collect();
    assert_eq!(accepted, STORED_TOO);
    Ok(())
}

#[tokio::test(crate = "meteor_net::testing::scoped")]
async fn only_the_commands_that_read_a_payload_take_one() {
    for spec in COMMANDS {
        let answer = dispatch(call(spec.name, "[", vec![1])).await;
        let message = answer.err().map(|error| error.message).unwrap_or_default();
        assert_eq!(
            message.contains("takes no payload"),
            !spec.takes_payload,
            "{}: {message}",
            spec.name
        );
    }
    let taking: Vec<_> = COMMANDS
        .iter()
        .filter(|spec| spec.takes_payload)
        .map(|spec| spec.name)
        .collect();
    assert_eq!(
        taking,
        [
            "qr_login_start",
            "qr_login_grant",
            "create_space",
            "set_room_avatar",
            "send_image",
            "scan_qr_verification",
            "save_file",
            "update_account_profile",
            "upload_image_to_user_pack",
        ]
    );
}
