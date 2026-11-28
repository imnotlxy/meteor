use super::take_in;
use crate::accounts::{Account, PasswordLogin, layout::AccountDir};
use crate::crypto::test_server::ALICE;
use crate::runtime::{Session, testing::App};
use crate::send::LeftDraft;
use futures_util::StreamExt;
use matrix_sdk_crypto::{
    olm::ExportedRoomKey,
    vodozemac::{
        Curve25519PublicKey, Curve25519SecretKey,
        megolm::{GroupSession, InboundGroupSession, SessionConfig},
    },
};
use meteor_dto::{ComposerDraftData, ComposerDraftSlotData};
use ruma::{OwnedRoomId, owned_room_id};
use serde_json::json;
use std::sync::Arc;

fn room() -> OwnedRoomId {
    owned_room_id!("!kept:localhost")
}

/// A room key of a session nobody but the account holding it knows.
fn room_key() -> (ExportedRoomKey, String) {
    let outbound = GroupSession::new(SessionConfig::version_1());
    let inbound = InboundGroupSession::new(&outbound.session_key(), SessionConfig::version_1());
    let sender = Curve25519PublicKey::from(&Curve25519SecretKey::new());
    let session_id = inbound.session_id();
    let key = serde_json::from_value(json!({
        "algorithm": "m.megolm.v1.aes-sha2",
        "room_id": room(),
        "sender_key": sender.to_base64(),
        "session_id": session_id,
        "session_key": inbound.export_at_first_known_index().to_base64(),
        "sender_claimed_keys": {},
        "forwarding_curve25519_key_chain": [],
    }));
    match key {
        Ok(key) => (key, session_id),
        Err(error) => panic!("{error}"),
    }
}

fn session_of(account: &Account) -> Arc<Session> {
    match account.session() {
        Some(session) => session,
        None => panic!("the account has no session"),
    }
}

async fn holds_key(session: &Session, session_id: &str) -> bool {
    let found = session
        .crypto
        .machine()
        .store()
        .get_inbound_group_session(&room(), session_id)
        .await;
    matches!(found, Ok(Some(_)))
}

async fn sign_in_again(app: &App) -> Arc<Account> {
    let login = PasswordLogin {
        expected_user_id: Some(ALICE.to_owned()),
        ..app.password_login("alice")
    };
    let signed_in = app.manager.password_login(&app.issued(), login).await;
    assert!(signed_in.is_ok(), "{signed_in:?}");
    app.foreground()
}

fn replaced_stores_of(dir: &AccountDir) -> Vec<std::path::PathBuf> {
    match dir.replaced_store_dirs() {
        Ok(stores) => stores,
        Err(error) => panic!("{error}"),
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn signing_in_again_brings_the_keys_and_drafts_of_the_ended_session_along() {
    let app = App::start("replaced-keys").await;
    let ended = app.login("alice").await;
    let (key, session_id) = room_key();
    {
        let session = session_of(&ended);
        let guard = session.crypto.guard().await;
        let guard = match guard {
            Ok(guard) => guard,
            Err(error) => panic!("{error}"),
        };
        let imported = guard
            .store()
            .import_room_keys(vec![key], None, |_, _| {})
            .await;
        assert!(imported.is_ok(), "{imported:?}");
        let draft = ComposerDraftData {
            plain_text: "not sent yet".to_owned(),
            html_text: None,
            target: None,
        };
        let saved = session
            .send
            .save_draft(&room(), None, ComposerDraftSlotData::Message, draft)
            .await;
        assert!(saved.is_ok(), "{saved:?}");
    }
    app.manager.session_over(ended.id()).await;
    drop(ended);

    let successor = sign_in_again(&app).await;
    let session = session_of(&successor);
    let mut received = session.crypto.machine().store().room_keys_received_stream();
    while !holds_key(&session, &session_id).await {
        received.next().await;
    }
    // Waits for the account's own taker, which may still be at the drafts.
    take_in(successor.dir(), &session).await;

    assert!(replaced_stores_of(successor.dir()).is_empty());
    let draft = session
        .send
        .load_draft(&room(), None, ComposerDraftSlotData::Message)
        .await;
    assert!(
        draft.as_ref().is_ok_and(|draft| draft
            .as_ref()
            .is_some_and(|draft| draft.plain_text == "not sent yet")),
        "{draft:?}"
    );
}

fn typed(text: &str) -> ComposerDraftData {
    ComposerDraftData {
        plain_text: text.to_owned(),
        html_text: None,
        target: None,
    }
}

fn left(text: &str) -> LeftDraft {
    LeftDraft {
        room_id: room(),
        thread: None,
        slot: ComposerDraftSlotData::Message,
        draft: typed(text),
    }
}

async fn message_draft(session: &Session) -> Option<String> {
    let draft = session
        .send
        .load_draft(&room(), None, ComposerDraftSlotData::Message)
        .await;
    match draft {
        Ok(draft) => draft.map(|draft| draft.plain_text),
        Err(error) => panic!("{error}"),
    }
}

/// Dart hears of the end only once the account is gone, with what the
/// composer's debounce held back still unstored.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_draft_handed_over_after_the_session_ended_comes_along_to_the_next_sign_in() {
    let app = App::start("left-drafts-ended").await;
    let ended = app.login("alice").await;
    let saved = session_of(&ended)
        .send
        .save_draft(
            &room(),
            None,
            ComposerDraftSlotData::Message,
            typed("stored"),
        )
        .await;
    assert!(saved.is_ok(), "{saved:?}");
    app.manager.session_over(ended.id()).await;
    let ended_id = ended.id().as_str().to_owned();
    drop(ended);

    let kept = app
        .manager
        .keep_left_drafts(&ended_id, vec![left("stored and typed on")])
        .await;
    assert!(kept.is_ok(), "{kept:?}");

    let successor = sign_in_again(&app).await;
    let session = session_of(&successor);
    take_in(successor.dir(), &session).await;
    assert_eq!(
        message_draft(&session).await.as_deref(),
        Some("stored and typed on")
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_draft_handed_over_for_a_running_account_goes_into_its_store() {
    let app = App::start("left-drafts-running").await;
    let account = app.login("alice").await;

    let kept = app
        .manager
        .keep_left_drafts(account.id().as_str(), vec![left("typed")])
        .await;

    assert!(kept.is_ok(), "{kept:?}");
    assert_eq!(
        message_draft(&session_of(&account)).await.as_deref(),
        Some("typed")
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_draft_handed_over_for_an_account_that_is_gone_goes_nowhere() {
    let app = App::start("left-drafts-gone").await;

    let kept = app
        .manager
        .keep_left_drafts("signed-out", vec![left("typed")])
        .await;

    assert!(kept.is_ok(), "{kept:?}");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_replaced_store_that_can_not_be_read_stays_for_the_next_try() {
    let app = App::start("replaced-keys-unreadable").await;
    let account = app.login("alice").await;
    let session = session_of(&account);
    let store = account.dir().path().join("replaced-stores").join("damaged");
    let made = std::fs::create_dir_all(&store).and_then(|()| {
        std::fs::write(
            store.join(meteor_crypto_store::DATABASE_NAME),
            "no database",
        )
    });
    assert!(made.is_ok(), "{made:?}");

    take_in(account.dir(), &session).await;

    assert_eq!(replaced_stores_of(account.dir()), [store]);
}
