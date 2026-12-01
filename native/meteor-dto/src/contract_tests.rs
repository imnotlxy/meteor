//! Holds the types Dart still reads and writes by hand, the `external` ones,
//! to what crosses between the two. Nothing generates their Dart, so both
//! sides are held to the same committed samples instead:
//!
//! - `fixtures/contract_from_rust.json` is what Rust sends of each of them,
//!   every variant with every field set and once more with whatever may be
//!   left out left out. This writes it, and
//!   `test/models/ffi_contract_test.dart` reads each sample with the
//!   hand-written `fromJson`.
//! - `fixtures/contract_from_dart.json` is what the hand-written `toJson`
//!   of Dart sends. The Dart test writes it, and this reads each sample.
//!
//! A shape changed on one side fails the test of the other. Both write
//! their file anew under `UPDATE_FFI_CONTRACT=1` and compare it otherwise.

use crate::{
    AddRoomsToSpaceData, AvatarChangeArgs, ChatReplyDetailsData, ChatSendFailureData,
    ChatSpoilerData, ComposerDraftTargetData, DecryptionFailureData, MessageContent,
    MessageContentKind, MessageDocumentData, MessageEmoteDocumentData, MessagePreviewData,
    MessageSearchFilterData, PreviewTextSpanData, PushNotificationData, RoomEventData,
    RoomEventKind, RoomThreadData, TimelineHistoryGap, UserIdentitiesChangedData,
    VerificationQrCodeData,
};
use meteor_dart_gen::rust::{Shape, Ty};
use meteor_dart_gen::{Externals, Surface};
use serde::Serialize;
use serde::de::DeserializeOwned;
use serde_json::{Map, Value, json};
use std::collections::BTreeSet;
use std::error::Error;
use std::fs;
use std::path::{Path, PathBuf};

type Checked<T = ()> = Result<T, Box<dyn Error>>;

fn checkout() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../..")
}

fn fixture(name: &str) -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("src/fixtures")
        .join(name)
}

/// What Rust sends of the type: a value of each variant with every field
/// set, and each again with nothing where there may be nothing. The values
/// are made up from what the generator reads of the type, read into the
/// type itself and written by it, so that they are what serde writes.
fn sent<T: Serialize + DeserializeOwned>(surface: &Surface, name: &str) -> Checked<Value> {
    let ty = Ty::Named(name.to_owned());
    let variants = match &surface.type_of(name)?.shape {
        Shape::Names(variants) | Shape::Union { variants, .. } | Shape::Keyed(variants) => {
            variants.len()
        }
        Shape::Struct(_) | Shape::Wrapper(_) | Shape::Tuple(_) => 1,
    };
    let mut full = Vec::new();
    let mut bare = Vec::new();
    for pick in 0..variants {
        let made = surface.sample(&ty, pick)?;
        let value: T = serde_json::from_value(made.clone())
            .map_err(|error| format!("{name}: {made}: {error}"))?;
        let written = serde_json::to_value(&value)?;
        assert_eq!(
            written, made,
            "{name} is not written as the generator reads it"
        );
        full.push(written);

        let made = surface.bare_sample(&ty, pick)?;
        let value: T = serde_json::from_value(made.clone())
            .map_err(|error| format!("{name}: {made}: {error}"))?;
        let written = serde_json::to_value(&value)?;
        if !full.contains(&written) && !bare.contains(&written) {
            bare.push(written);
        }
    }
    Ok(json!({ "full": full, "bare": bare }))
}

fn from_rust(surface: &Surface) -> Checked<Map<String, Value>> {
    let mut samples = Map::new();
    macro_rules! sent {
        ($($of:ident),* $(,)?) => {$(
            samples.insert(stringify!($of).to_owned(), sent::<$of>(surface, stringify!($of))?);
        )*};
    }
    sent!(
        AddRoomsToSpaceData,
        ChatReplyDetailsData,
        ChatSendFailureData,
        ChatSpoilerData,
        ComposerDraftTargetData,
        DecryptionFailureData,
        MessageContent,
        MessageDocumentData,
        MessageEmoteDocumentData,
        MessagePreviewData,
        PreviewTextSpanData,
        PushNotificationData,
        RoomEventData,
        RoomEventKind,
        RoomThreadData,
        TimelineHistoryGap,
        UserIdentitiesChangedData,
        VerificationQrCodeData,
    );
    Ok(samples)
}

/// The types Dart writes by hand and Rust only reads, which
/// [`rust_reads_what_dart_sends`] holds to what Dart sends.
const ONLY_READ: [&str; 2] = ["AvatarChangeArgs", "MessageSearchFilterData"];

#[test]
fn every_type_dart_writes_by_hand_has_its_samples() -> Checked {
    let surface = Surface::read(&checkout(), Externals::Kept)?;
    let by_hand: BTreeSet<&str> = surface
        .types
        .values()
        .filter(|def| def.hints.value("external").is_some())
        .map(|def| def.rust.as_str())
        .collect();
    let samples = from_rust(&surface)?;
    let sampled: BTreeSet<&str> = samples
        .keys()
        .map(String::as_str)
        .chain(ONLY_READ)
        .collect();
    assert_eq!(sampled, by_hand);
    Ok(())
}

#[test]
fn what_rust_sends_is_what_the_committed_samples_hold() -> Checked {
    let surface = Surface::read(&checkout(), Externals::Kept)?;
    let mut written = serde_json::to_string_pretty(&from_rust(&surface)?)?;
    written.push('\n');
    let path = fixture("contract_from_rust.json");
    if std::env::var_os("UPDATE_FFI_CONTRACT").is_some() {
        fs::write(&path, &written)?;
    }
    let committed = fs::read_to_string(&path).unwrap_or_default();
    assert!(
        committed == written,
        "what Rust sends changed: write {} anew with UPDATE_FFI_CONTRACT=1 and see that \
         test/models/ffi_contract_test.dart still reads it",
        path.display()
    );
    Ok(())
}

fn sent_by_dart(name: &str) -> Checked<Vec<Value>> {
    let path = fixture("contract_from_dart.json");
    let all: Map<String, Value> = serde_json::from_str(&fs::read_to_string(path)?)?;
    match all.get(name) {
        Some(Value::Array(samples)) if !samples.is_empty() => Ok(samples.clone()),
        _ => Err(format!("Dart sends no sample of {name}").into()),
    }
}

fn with_an_unknown_key(sample: &Value) -> Value {
    let mut changed = sample.clone();
    if let Value::Object(object) = &mut changed {
        object.insert("noSuchKey".to_owned(), json!(1));
    }
    changed
}

#[test]
fn rust_reads_the_avatar_changes_dart_sends() -> Checked {
    let samples = sent_by_dart("AvatarChangeArgs")?;
    let mut kinds = BTreeSet::new();
    for sample in &samples {
        let change: AvatarChangeArgs =
            serde_json::from_value(sample.clone()).map_err(|error| format!("{sample}: {error}"))?;
        // The kind also says what the payload beside it is for.
        let kind = match change {
            AvatarChangeArgs::Keep {} => "keep",
            AvatarChangeArgs::Replace { content_type } => {
                assert_eq!(sample.get("contentType"), Some(&json!(content_type)));
                match content_type {
                    Some(_) => "replace as a type",
                    None => "replace",
                }
            }
            AvatarChangeArgs::Remove {} => "remove",
        };
        if kind != "replace as a type" {
            assert_eq!(sample.get("kind"), Some(&json!(kind)));
        }
        kinds.insert(kind);
        let unknown = with_an_unknown_key(sample);
        assert!(serde_json::from_value::<AvatarChangeArgs>(unknown).is_err());
    }
    let all = ["keep", "remove", "replace", "replace as a type"];
    assert_eq!(kinds.into_iter().collect::<Vec<_>>(), all);
    Ok(())
}

const DAY_MILLIS: i64 = 24 * 60 * 60 * 1000;

#[test]
fn rust_reads_the_search_filters_dart_sends() -> Checked {
    let samples = sent_by_dart("MessageSearchFilterData")?;
    let mut filters = Vec::new();
    for sample in &samples {
        let filter: MessageSearchFilterData =
            serde_json::from_value(sample.clone()).map_err(|error| format!("{sample}: {error}"))?;
        let unknown = with_an_unknown_key(sample);
        assert!(serde_json::from_value::<MessageSearchFilterData>(unknown).is_err());
        filters.push(filter);
    }
    let [none, narrowed] = filters.as_slice() else {
        return Err(format!("{} filters", filters.len()).into());
    };
    assert!(none.sender_ids.is_empty() && none.kinds.is_empty());
    assert_eq!((none.from_millis, none.until_millis), (None, None));

    assert_eq!(narrowed.sender_ids, ["@alice:localhost", "@bob:localhost"]);
    // The first to the third of March 2026, which Dart sends as its local
    // midnights and its test moves to UTC for this file: the end is the
    // start of the day after the last, which the search leaves out.
    let first_of_march = 1_772_323_200_000;
    assert_eq!(narrowed.from_millis, Some(first_of_march));
    assert_eq!(narrowed.until_millis, Some(first_of_march + 3 * DAY_MILLIS));
    let every_kind = [
        MessageContentKind::Text,
        MessageContentKind::Image,
        MessageContentKind::Video,
        MessageContentKind::File,
        MessageContentKind::Voice,
    ];
    assert_eq!(narrowed.kinds, every_kind);
    let surface = Surface::read(&checkout(), Externals::Kept)?;
    let Shape::Names(kinds) = &surface.type_of("MessageContentKind")?.shape else {
        return Err("MessageContentKind is no enum of names".into());
    };
    assert_eq!(kinds.len(), every_kind.len());
    Ok(())
}

#[test]
fn rust_reads_the_draft_targets_dart_sends() -> Checked {
    let samples = sent_by_dart("ComposerDraftTargetData")?;
    let mut targets = Vec::new();
    for sample in &samples {
        let target: ComposerDraftTargetData =
            serde_json::from_value(sample.clone()).map_err(|error| format!("{sample}: {error}"))?;
        // Drafts are stored, and what a newer version of the app stored
        // with more in it still reads.
        let unknown = with_an_unknown_key(sample);
        assert_eq!(
            serde_json::from_value::<ComposerDraftTargetData>(unknown)?,
            target
        );
        // What Dart sends is what Rust stores and sends back.
        assert_eq!(&serde_json::to_value(&target)?, sample);
        targets.push(target);
    }
    let event_id = "$target:localhost".to_owned();
    assert_eq!(
        targets,
        [
            ComposerDraftTargetData::Reply {
                event_id: event_id.clone()
            },
            ComposerDraftTargetData::Edit { event_id },
        ]
    );
    Ok(())
}
