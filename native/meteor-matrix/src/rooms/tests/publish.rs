//! Reads for publishing finish in any order. These hold one back with a
//! barrier inside the read, so that the order is the test's.

use super::{Fixture, ROOM, TestResult, joined_room, next_change, room_id, text, update};
use serde_json::json;
use std::sync::{PoisonError, mpsc};
use tokio::sync::oneshot;

const OTHER: &str = "!other:localhost";

/// A publish that goes on after `release`, and tells on having read.
struct HeldRead {
    has_read: oneshot::Receiver<()>,
    release: mpsc::Sender<()>,
}

fn hold_next_read(fixture: &Fixture) -> HeldRead {
    let (read, has_read) = oneshot::channel();
    let (release, released) = mpsc::channel();
    let pause = Box::new(move || {
        let _ = read.send(());
        let _ = released.recv();
    });
    *fixture
        .model
        .read_pause
        .lock()
        .unwrap_or_else(PoisonError::into_inner) = Some(pause);
    HeldRead { has_read, release }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_old_read_finishing_last_does_not_bring_the_old_row_back() -> TestResult {
    let fixture = Fixture::new("stale-read").await?;
    fixture.joined(ROOM, vec![text("$a", "one")]).await?;
    let mut changes = fixture.model.subscribe();
    let held = hold_next_read(&fixture);

    let old = fixture.sync_room(ROOM, update(vec![text("$b", "two")]));
    let newer = async {
        held.has_read.await?;
        fixture
            .sync_room(ROOM, update(vec![text("$c", "three")]))
            .await?;
        assert_eq!(fixture.preview_body(ROOM)?.as_deref(), Some("three"));
        held.release.send(())?;
        Ok::<_, Box<dyn std::error::Error>>(())
    };
    let (old, newer) = tokio::join!(old, newer);
    old?;
    newer?;

    assert_eq!(fixture.preview_body(ROOM)?.as_deref(), Some("three"));
    let change = next_change(&mut changes).await?;
    assert_eq!(change.changed, [room_id(ROOM)]);
    assert_eq!(change.revision, fixture.model.snapshot().revision);
    assert!(next_change(&mut changes).await.is_err());
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_old_read_finishing_last_does_not_bring_a_forgotten_room_back() -> TestResult {
    let fixture = Fixture::new("stale-removed").await?;
    fixture.joined(ROOM, vec![text("$a", "one")]).await?;
    let held = hold_next_read(&fixture);

    let old = fixture.sync_room(ROOM, update(vec![text("$b", "two")]));
    let forgetting = async {
        held.has_read.await?;
        fixture.model.forget_room(room_id(ROOM)).await?;
        held.release.send(())?;
        Ok::<_, Box<dyn std::error::Error>>(())
    };
    let (old, forgetting) = tokio::join!(old, forgetting);
    old?;
    forgetting?;

    assert_eq!(fixture.try_row(ROOM)?, None);
    Ok(())
}

/// Only what the later read covers gives way, and the rest of the old one is
/// news with a revision of its own, after the one that went out first.
#[tokio::test(crate = "crate::testing::scoped")]
async fn an_old_read_still_brings_the_rooms_no_later_read_covers() -> TestResult {
    let fixture = Fixture::new("stale-partly").await?;
    fixture.joined(ROOM, vec![text("$a", "one")]).await?;
    fixture.joined(OTHER, vec![text("$b", "one")]).await?;
    let mut changes = fixture.model.subscribe();
    let held = hold_next_read(&fixture);

    let old = fixture.sync(json!({ "rooms": {
        ROOM: update(vec![text("$c", "two")]),
        OTHER: update(vec![text("$d", "two")]),
    } }));
    let newer = async {
        held.has_read.await?;
        fixture
            .sync_room(ROOM, update(vec![text("$e", "three")]))
            .await?;
        held.release.send(())?;
        Ok::<_, Box<dyn std::error::Error>>(())
    };
    let (old, newer) = tokio::join!(old, newer);
    old?;
    newer?;

    assert_eq!(fixture.preview_body(ROOM)?.as_deref(), Some("three"));
    assert_eq!(fixture.preview_body(OTHER)?.as_deref(), Some("two"));
    let first = next_change(&mut changes).await?;
    let second = next_change(&mut changes).await?;
    assert_eq!(first.changed, [room_id(ROOM)]);
    assert_eq!(second.changed, [room_id(OTHER)]);
    assert!(second.revision > first.revision);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_order_of_the_commits_stands_for_a_room_new_to_the_list() -> TestResult {
    let fixture = Fixture::new("stale-new").await?;
    let held = hold_next_read(&fixture);

    let old = fixture.sync_room(ROOM, joined_room(vec![text("$a", "one")]));
    let newer = async {
        held.has_read.await?;
        fixture
            .sync_room(ROOM, update(vec![text("$b", "two")]))
            .await?;
        held.release.send(())?;
        Ok::<_, Box<dyn std::error::Error>>(())
    };
    let (old, newer) = tokio::join!(old, newer);
    old?;
    newer?;

    assert_eq!(fixture.preview_body(ROOM)?.as_deref(), Some("two"));
    Ok(())
}
