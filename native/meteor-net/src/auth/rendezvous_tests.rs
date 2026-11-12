//! Rendezvous sessions against a server that keeps them like a homeserver.

use super::{Rendezvous, RendezvousError, RendezvousKind, RendezvousSupport};
use crate::{
    NetError,
    testing::{Asked, FakeRendezvous, Requests, Route, headed_server},
    transport::Net,
};
use serde_json::json;
use std::{
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
    },
    time::Duration,
};
use url::Url;

const QUICK: Duration = Duration::from_millis(5);

fn versions(with_etag_sessions: bool) -> Route {
    Route::ok(json!({
        "versions": ["v1.15"],
        "unstable_features": { "org.matrix.msc4108": with_etag_sessions },
    }))
}

async fn server_with(sessions: FakeRendezvous) -> (Net, Requests) {
    server_answering(move |asked| sessions.answer(asked)).await
}

async fn server_answering(
    answer: impl Fn(&Asked) -> Option<Route> + Send + Sync + 'static,
) -> (Net, Requests) {
    let (homeserver, requests) =
        headed_server(move |asked| answer(asked).unwrap_or_else(|| versions(true))).await;
    (net_at(&homeserver), requests)
}

fn net_at(homeserver: &str) -> Net {
    let url = Url::parse(homeserver).unwrap_or_else(|error| panic!("{error}"));
    Net::anonymous(url).unwrap_or_else(|error| panic!("{error}"))
}

async fn created(net: &Net, kind: RendezvousKind) -> Rendezvous {
    match Rendezvous::create(net, kind).await {
        Ok(session) => session.polling_every(QUICK),
        Err(error) => panic!("{error}"),
    }
}

async fn joined(net: &Net, other: &Rendezvous) -> (Rendezvous, String) {
    let joining = match (other.url(), other.id()) {
        (Some(url), _) => Rendezvous::join_etag(net, url.clone()).await,
        (None, Some(id)) => Rendezvous::join_sequenced(net, id).await,
        (None, None) => panic!("the session is nowhere"),
    };
    match joining {
        Ok((session, held)) => (session.polling_every(QUICK), held),
        Err(error) => panic!("{error}"),
    }
}

async fn sent(session: &mut Rendezvous, data: &str) {
    if let Err(error) = session.send(data.to_owned()).await {
        panic!("{error}");
    }
}

async fn received(session: &mut Rendezvous) -> String {
    match session.receive().await {
        Ok(data) => data,
        Err(error) => panic!("{error}"),
    }
}

async fn payloads_go_both_ways(kind: RendezvousKind) {
    let (net, _) = server_with(FakeRendezvous::default()).await;
    let mut creator = created(&net, kind).await;
    let (mut joiner, held) = joined(&net, &creator).await;
    assert_eq!(held, "");
    assert_eq!(joiner.kind(), kind);

    sent(&mut joiner, "hello").await;
    assert_eq!(received(&mut creator).await, "hello");
    sent(&mut creator, "hello yourself").await;
    assert_eq!(received(&mut joiner).await, "hello yourself");
}

#[tokio::test]
async fn payloads_go_both_ways_through_an_etag_session() {
    payloads_go_both_ways(RendezvousKind::Etag).await;
}

#[tokio::test]
async fn payloads_go_both_ways_through_a_sequenced_session() {
    payloads_go_both_ways(RendezvousKind::Sequenced).await;
}

async fn a_side_does_not_receive_what_it_sent(kind: RendezvousKind) {
    let (net, _) = server_with(FakeRendezvous::default()).await;
    let mut creator = created(&net, kind).await;
    let (mut joiner, _) = joined(&net, &creator).await;

    sent(&mut creator, "mine").await;
    let waiting = tokio::spawn(async move { received(&mut creator).await });
    assert_eq!(received(&mut joiner).await, "mine");
    sent(&mut joiner, "theirs").await;

    assert_eq!(waiting.await.ok().as_deref(), Some("theirs"));
}

#[tokio::test]
async fn an_etag_side_does_not_receive_what_it_sent() {
    a_side_does_not_receive_what_it_sent(RendezvousKind::Etag).await;
}

#[tokio::test]
async fn a_sequenced_side_does_not_receive_what_it_sent() {
    a_side_does_not_receive_what_it_sent(RendezvousKind::Sequenced).await;
}

async fn writing_over_an_unseen_payload_is_refused(kind: RendezvousKind) {
    let sessions = FakeRendezvous::default();
    let (net, _) = server_with(sessions.clone()).await;
    let mut creator = created(&net, kind).await;
    sessions.intrude("someone else's");

    let refused = creator.send("mine".to_owned()).await;

    assert!(
        matches!(refused, Err(RendezvousError::ConcurrentWrite)),
        "{refused:?}"
    );
    assert_eq!(sessions.payloads(), ["someone else's"]);
}

#[tokio::test]
async fn writing_over_an_unseen_payload_is_refused_by_etag() {
    writing_over_an_unseen_payload_is_refused(RendezvousKind::Etag).await;
}

#[tokio::test]
async fn writing_over_an_unseen_payload_is_refused_by_sequence_token() {
    writing_over_an_unseen_payload_is_refused(RendezvousKind::Sequenced).await;
}

async fn a_session_the_other_side_closed_has_ended(kind: RendezvousKind) {
    let sessions = FakeRendezvous::default();
    let (net, _) = server_with(sessions.clone()).await;
    let mut creator = created(&net, kind).await;
    let (joiner, _) = joined(&net, &creator).await;

    joiner.close().await;

    assert_eq!(sessions.open(), 0);
    let ended = creator.receive().await;
    assert!(matches!(ended, Err(RendezvousError::Ended)), "{ended:?}");
    let ended = creator.send("late".to_owned()).await;
    assert!(matches!(ended, Err(RendezvousError::Ended)), "{ended:?}");
}

#[tokio::test]
async fn an_etag_session_the_other_side_closed_has_ended() {
    a_session_the_other_side_closed_has_ended(RendezvousKind::Etag).await;
}

#[tokio::test]
async fn a_sequenced_session_the_other_side_closed_has_ended() {
    a_session_the_other_side_closed_has_ended(RendezvousKind::Sequenced).await;
}

async fn waiting_ends_when_the_server_said_the_session_does(kind: RendezvousKind) {
    let sessions = FakeRendezvous::default().living_for(Duration::from_secs(1));
    let (net, _) = server_with(sessions).await;
    let mut creator = created(&net, kind).await;

    let ended = creator.receive().await;

    assert!(matches!(ended, Err(RendezvousError::Expired)), "{ended:?}");
}

#[tokio::test]
async fn waiting_ends_when_the_server_said_an_etag_session_does() {
    waiting_ends_when_the_server_said_the_session_does(RendezvousKind::Etag).await;
}

#[tokio::test]
async fn waiting_ends_when_the_server_said_a_sequenced_session_does() {
    waiting_ends_when_the_server_said_the_session_does(RendezvousKind::Sequenced).await;
}

#[tokio::test]
async fn a_payload_whose_answer_was_lost_is_written_once() {
    let sessions = FakeRendezvous::default();
    let lost = Arc::new(AtomicBool::new(false));
    let (net, requests) = server_answering({
        let sessions = sessions.clone();
        let lost = lost.clone();
        move |asked| {
            let answer = sessions.answer(asked);
            let first_write = asked.line.starts_with("PUT") && !lost.swap(true, Ordering::SeqCst);
            if first_write {
                Some(Route::hang_up())
            } else {
                answer
            }
        }
    })
    .await;
    let mut creator = created(&net, RendezvousKind::Sequenced).await;
    let (mut joiner, _) = joined(&net, &creator).await;

    sent(&mut creator, "once").await;

    assert_eq!(requests.count("PUT "), 2);
    assert_eq!(received(&mut joiner).await, "once");
    sent(&mut joiner, "answer").await;
    assert_eq!(received(&mut creator).await, "answer");
}

#[tokio::test]
async fn each_kind_of_session_is_written_in_its_own_content_type() {
    let sessions = FakeRendezvous::default();
    let content_types = Arc::new(Mutex::new(Vec::new()));
    let (net, _) = server_answering({
        let sessions = sessions.clone();
        let content_types = content_types.clone();
        move |asked| {
            if asked.line.starts_with("POST") || asked.line.starts_with("PUT") {
                let content_type = asked.header("content-type").unwrap_or_default().to_owned();
                content_types
                    .lock()
                    .unwrap_or_else(|poisoned| poisoned.into_inner())
                    .push(content_type);
            }
            sessions.answer(asked)
        }
    })
    .await;

    let mut etag = created(&net, RendezvousKind::Etag).await;
    sent(&mut etag, "text").await;
    let mut sequenced = created(&net, RendezvousKind::Sequenced).await;
    sent(&mut sequenced, "json").await;

    let content_types = content_types
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
        .clone();
    assert_eq!(
        content_types,
        [
            "text/plain",
            "text/plain",
            "application/json",
            "application/json"
        ]
    );
}

#[tokio::test]
async fn a_server_says_which_sessions_it_keeps() {
    let (both, _) = server_with(FakeRendezvous::default()).await;
    let (etag_only, _) = server_with(FakeRendezvous::default().without_sequenced()).await;
    let closed = FakeRendezvous::default().creating_with_token_only();
    let (creating_closed, _) = server_answering(move |asked| {
        Some(closed.answer(asked).unwrap_or_else(|| versions(false)))
    })
    .await;
    let (neither, _) = server_answering(|_| Some(versions(false))).await;

    let support = |net: Net| async move {
        match RendezvousSupport::of(&net).await {
            Ok(support) => (support.etag, support.sequenced, support.kept),
            Err(error) => panic!("{error}"),
        }
    };
    assert_eq!(support(both).await, (true, true, true));
    assert_eq!(support(etag_only).await, (true, false, true));
    assert_eq!(support(creating_closed).await, (false, false, true));
    assert_eq!(support(neither).await, (false, false, false));
}

/// A server that answers the question for MSC4388 sessions with `answer`.
async fn asked_for_sequenced(with_etag_sessions: bool, answer: fn() -> Route) -> Net {
    let (net, _) = server_answering(move |asked| {
        let (_, path) = asked.target();
        Some(if path.contains("msc4388/rendezvous") {
            answer()
        } else {
            versions(with_etag_sessions)
        })
    })
    .await;
    net
}

fn broken() -> Route {
    Route::with_status(
        "500 Internal Server Error",
        json!({ "errcode": "M_UNKNOWN", "error": "try later" }),
    )
}

fn page_of_a_proxy() -> Route {
    Route::page("404 Not Found", "<html>no such page</html>")
}

fn unrecognized() -> Route {
    Route::with_status(
        "404 Not Found",
        json!({ "errcode": "M_UNRECOGNIZED", "error": "Unrecognized request" }),
    )
}

#[tokio::test]
async fn sessions_of_2024_stand_when_the_question_for_msc4388_ones_failed() {
    for failing in [broken, page_of_a_proxy] {
        let net = asked_for_sequenced(true, failing).await;

        let support = RendezvousSupport::of(&net).await;

        let etag_only = RendezvousSupport {
            etag: true,
            sequenced: false,
            kept: true,
        };
        assert_eq!(support.ok(), Some(etag_only));
    }
}

#[tokio::test]
async fn a_server_that_could_not_say_is_not_one_without_sessions() {
    let failed = asked_for_sequenced(false, broken).await;
    let failed = RendezvousSupport::of(&failed).await;
    let status = failed.as_ref().err().and_then(NetError::status);
    assert_eq!(
        status.map(|status| status.as_u16()),
        Some(500),
        "{failed:?}"
    );

    let proxied = asked_for_sequenced(false, page_of_a_proxy).await;
    let proxied = RendezvousSupport::of(&proxied).await;
    assert!(proxied.is_err(), "{proxied:?}");

    let without = asked_for_sequenced(false, unrecognized).await;
    let without = RendezvousSupport::of(&without).await;
    assert_eq!(without.ok(), Some(RendezvousSupport::default()));
}

#[tokio::test]
async fn a_session_that_holds_no_json_is_unreadable() {
    let (net, _) = server_answering(|asked| {
        asked
            .line
            .contains("io.element.msc4388")
            .then(|| Route::page("200 OK", "<html>"))
    })
    .await;

    let unreadable = Rendezvous::create(&net, RendezvousKind::Sequenced).await;

    assert!(
        matches!(unreadable, Err(RendezvousError::Unreadable(_))),
        "{:?}",
        unreadable.err()
    );
}

#[tokio::test]
async fn joining_a_session_that_is_gone_finds_it_expired() {
    let sessions = FakeRendezvous::default();
    let (net, _) = server_with(sessions.clone()).await;
    let creator = created(&net, RendezvousKind::Etag).await;
    let url = creator.url().cloned().unwrap_or_else(|| panic!("no url"));
    sessions.end_all();

    let joining = Rendezvous::join_etag(&net, url).await;

    assert!(
        matches!(joining, Err(RendezvousError::Expired)),
        "{joining:?}"
    );
}
