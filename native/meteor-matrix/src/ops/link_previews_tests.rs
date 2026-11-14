use super::*;
use crate::crypto::test_server::ALICE;
use crate::runtime::testing::{App, member, new_room};
use meteor_dto::HubResult;
use meteor_net::testing::Route;
use serde_json::json;

const PAGE: &str = "https://example.org/rocket";
const CLEAR: &str = "!clear:localhost";
const ENCRYPTED: &str = "!encrypted:localhost";
const UNSETTLED: &str = "!unsettled:localhost";

/// Alice in a room known to be unencrypted, one known to be encrypted, and
/// one sync told nothing of its encryption yet, as right after joining.
async fn signed_in(test: &str) -> (App, Arc<Account>) {
    let app = App::start(test).await;
    let account = app.login("alice").await;
    let unsettled = json!({ "required_state": [member(ALICE, "join", None)], "timeline": [] });
    app.sync_rooms(json!({
        CLEAR: new_room(vec![member(ALICE, "join", None)], false),
        ENCRYPTED: new_room(vec![member(ALICE, "join", None)], true),
        UNSETTLED: unsettled,
    }))
    .await;
    (app, account)
}

async fn link_preview(account: &Arc<Account>, url: &str) -> HubResult<LinkPreviewAnswerData> {
    super::link_preview(account, CLEAR, url, false).await
}

fn answer(app: &App, text: &'static str, route: Route) {
    app.server.state().failures.push((text, route));
}

fn asked(app: &App) -> usize {
    app.server.requests.count("/preview_url")
}

fn page(title: &str) -> Route {
    Route::ok(json!({
        "og:title": title,
        "og:description": "A rocket goes up.",
        "og:image": "mxc://localhost/picture",
        "og:image:width": 64,
        "og:image:height": 32,
    }))
}

async fn preview(account: &Arc<Account>, url: &str) -> Option<LinkPreviewData> {
    match link_preview(account, url).await {
        Ok(answer) => answer.preview,
        Err(error) => panic!("{error:?}"),
    }
}

fn title(preview: Option<LinkPreviewData>) -> Option<String> {
    preview.and_then(|preview| preview.title)
}

/// Makes the stored answer about `url` as old as `age`.
async fn age_answer(account: &Arc<Account>, url: &'static str, age: Duration) {
    let session = session_of(account).unwrap_or_else(|error| panic!("{error:?}"));
    let written = session
        .store
        .write_replayable(move |tx| {
            let Some(mut row) = tx.link_preview(url)? else {
                panic!("nothing stored for {url}");
            };
            row.fetched_at = before(MilliSecondsSinceUnixEpoch::now(), age);
            tx.put_link_preview(&row)
        })
        .await;
    written.unwrap_or_else(|error| panic!("{error}"));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_page_is_asked_about_once_and_its_preview_kept() {
    let (app, account) = signed_in("a_page_is_asked_about_once_and_its_preview_kept").await;
    answer(&app, "/preview_url", page("Rocket launch"));

    let first = preview(&account, PAGE).await;
    let again = preview(&account, PAGE).await;

    assert_eq!(first, again);
    let Some(first) = first else {
        panic!("no preview");
    };
    assert_eq!(first.url, PAGE);
    assert_eq!(first.title.as_deref(), Some("Rocket launch"));
    assert_eq!(
        first.image_source.as_deref(),
        Some(r#"{"url":"mxc://localhost/picture"}"#)
    );
    assert_eq!(asked(&app), 1);
    let lines = app.server.requests.lines();
    let request = lines.iter().find(|line| line.contains("/preview_url"));
    assert!(
        request.is_some_and(|line| line.contains("/_matrix/client/v1/media/preview_url?url=")),
        "{request:?}"
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_preview_older_than_a_day_is_asked_for_again() {
    let (app, account) = signed_in("a_preview_older_than_a_day_is_asked_for_again").await;
    answer(&app, "/preview_url", page("Old"));
    preview(&account, PAGE).await;

    age_answer(&account, PAGE, ANSWER_LASTS - Duration::from_secs(60)).await;
    assert_eq!(title(preview(&account, PAGE).await).as_deref(), Some("Old"));
    age_answer(&account, PAGE, ANSWER_LASTS + Duration::from_secs(60)).await;
    answer(&app, "/preview_url", page("New"));

    assert_eq!(title(preview(&account, PAGE).await).as_deref(), Some("New"));
    assert_eq!(asked(&app), 2);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn previews_of_one_page_asked_for_together_take_one_request() {
    let (app, account) = signed_in("previews_of_one_page_asked_for_together").await;
    answer(&app, "/preview_url", page("Rocket launch"));
    let held = app.server.requests.hold("/preview_url");

    let first = tokio::spawn({
        let account = account.clone();
        async move { preview(&account, PAGE).await }
    });
    held.until_arrived().await;
    let second = tokio::spawn({
        let account = account.clone();
        async move { preview(&account, PAGE).await }
    });
    let session = session_of(&account).unwrap_or_else(|error| panic!("{error:?}"));
    let lock = session.link_previews.fetches.of(PAGE);
    while Arc::strong_count(&lock) < 3 {
        tokio::task::yield_now().await;
    }
    held.release();

    for preview in [first.await, second.await] {
        let preview = preview.unwrap_or_else(|error| panic!("{error}"));
        assert_eq!(title(preview).as_deref(), Some("Rocket launch"));
    }
    assert_eq!(asked(&app), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_page_the_server_could_not_read_is_not_asked_about_again_for_an_hour() {
    let (app, account) = signed_in("a_page_the_server_could_not_read").await;
    let failure = json!({ "errcode": "M_UNKNOWN", "error": "the page did not answer" });
    answer(
        &app,
        "/preview_url",
        Route::with_status("502 Bad Gateway", failure),
    );

    assert_eq!(preview(&account, PAGE).await, None);
    assert_eq!(preview(&account, PAGE).await, None);
    assert_eq!(asked(&app), 1);

    age_answer(&account, PAGE, FAILURE_LASTS + Duration::from_secs(60)).await;
    answer(&app, "/preview_url", page("Back"));

    assert_eq!(
        title(preview(&account, PAGE).await).as_deref(),
        Some("Back")
    );
    assert_eq!(asked(&app), 2);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_page_the_server_does_not_find_stops_only_that_page() {
    let (app, account) = signed_in("a_page_the_server_does_not_find").await;
    let not_found = json!({ "errcode": "M_NOT_FOUND", "error": "no such page" });
    answer(
        &app,
        "/preview_url",
        Route::with_status("404 Not Found", not_found),
    );
    answer(&app, "/preview_url", page("Other"));

    assert_eq!(preview(&account, PAGE).await, None);
    let other = preview(&account, "https://example.org/other").await;

    assert_eq!(title(other).as_deref(), Some("Other"));
    assert_eq!(asked(&app), 2);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_server_without_previews_is_not_asked_again_until_its_versions_change() {
    let (app, account) = signed_in("a_server_without_previews_is_not_asked_again").await;
    let session = session_of(&account).unwrap_or_else(|error| panic!("{error:?}"));

    assert_eq!(preview(&account, PAGE).await, None);
    assert_eq!(preview(&account, "https://example.org/other").await, None);
    assert_eq!(asked(&app), 1);

    session.net.forget_supported_versions().await;
    assert_eq!(preview(&account, "https://example.org/third").await, None);
    assert_eq!(asked(&app), 1);

    let upgraded = json!({
        "versions": ["v1.11", "v1.12"],
        "unstable_features": { "org.matrix.simplified_msc3575": true },
    });
    answer(&app, "/versions", Route::ok(upgraded));
    session.net.forget_supported_versions().await;
    answer(&app, "/preview_url", page("Now with previews"));

    let after_upgrade = preview(&account, "https://example.org/fourth").await;

    assert_eq!(title(after_upgrade).as_deref(), Some("Now with previews"));
    assert_eq!(asked(&app), 2);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_server_that_answers_with_a_bare_404_has_no_previews() {
    let (app, account) = signed_in("a_server_that_answers_with_a_bare_404").await;
    answer(
        &app,
        "/preview_url",
        Route::page("404 Not Found", "<html>Not Found</html>"),
    );

    assert_eq!(preview(&account, PAGE).await, None);
    assert_eq!(preview(&account, "https://example.org/other").await, None);

    assert_eq!(asked(&app), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_page_with_nothing_for_a_card_has_no_preview_and_is_kept() {
    let (app, account) = signed_in("a_page_with_nothing_for_a_card").await;
    answer(&app, "/preview_url", Route::ok(json!({})));

    assert_eq!(preview(&account, PAGE).await, None);
    assert_eq!(preview(&account, PAGE).await, None);

    assert_eq!(asked(&app), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn only_web_pages_are_asked_about() {
    let (app, account) = signed_in("only_web_pages_are_asked_about").await;

    for url in [
        "mxc://localhost/picture",
        "matrix:r/room:localhost",
        "not a link",
    ] {
        let refused = link_preview(&account, url).await;
        assert!(
            matches!(&refused, Err(error) if error.code == ErrorCode::Invalid),
            "{url}: {refused:?}"
        );
    }

    assert_eq!(asked(&app), 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_homeserver_that_did_not_answer_is_asked_again() {
    let (app, account) = signed_in("a_homeserver_that_did_not_answer").await;
    answer(&app, "/preview_url", Route::hang_up());
    answer(&app, "/preview_url", page("Answered"));

    assert!(link_preview(&account, PAGE).await.is_err());
    let again = preview(&account, PAGE).await;

    assert_eq!(title(again).as_deref(), Some("Answered"));
    assert_eq!(asked(&app), 2);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn links_with_credentials_or_to_local_addresses_are_not_asked_about() {
    let (app, account) = signed_in("links_with_credentials_or_to_local_addresses").await;

    for url in [
        "https://alice:secret@example.org/path",
        "https://alice@example.org/path",
        "http://localhost:8008/admin",
        "http://LocalHost./admin",
        "http://router.localhost/",
        "http://127.0.0.1/",
        "http://127.1/",
        "http://2130706433/",
        "http://0x7f000001/",
        "http://0.0.0.0/",
        "http://10.1.2.3/",
        "http://172.16.0.1/",
        "http://192.168.1.10/private",
        "http://169.254.169.254/latest/meta-data",
        "http://100.64.0.1/",
        "http://[::1]/",
        "http://[::]/",
        "http://[fc00::1]/",
        "http://[fd12:3456::1]/",
        "http://[fe80::1]/",
        "http://[::ffff:192.168.1.10]/",
        "http://[::ffff:127.0.0.1]/",
    ] {
        let refused = link_preview(&account, url).await;
        assert!(
            matches!(&refused, Err(error) if error.code == ErrorCode::Invalid),
            "{url}: {refused:?}"
        );
    }

    assert_eq!(asked(&app), 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn public_addresses_are_asked_about() {
    let (app, account) = signed_in("public_addresses_are_asked_about").await;
    for _ in 0..3 {
        answer(&app, "/preview_url", page("Public"));
    }

    for url in [
        "http://93.184.215.14/",
        "http://[2606:4700::1111]/",
        "https://localhost.example.org/",
    ] {
        assert_eq!(
            title(preview(&account, url).await).as_deref(),
            Some("Public")
        );
    }

    assert_eq!(asked(&app), 3);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_answer_says_how_long_it_holds() {
    let (app, account) = signed_in("an_answer_says_how_long_it_holds").await;
    answer(&app, "/preview_url", page("Rocket launch"));
    let failure = json!({ "errcode": "M_UNKNOWN", "error": "the page did not answer" });
    answer(
        &app,
        "/preview_url",
        Route::with_status("502 Bad Gateway", failure),
    );
    let lasts = |answer: &LinkPreviewAnswerData| {
        let now = u64::from(MilliSecondsSinceUnixEpoch::now().0);
        answer.fresh_until.map(|until| until.saturating_sub(now))
    };

    let page = link_preview(&account, PAGE)
        .await
        .unwrap_or_else(|error| panic!("{error}"));
    let failed = link_preview(&account, "https://example.org/broken")
        .await
        .unwrap_or_else(|error| panic!("{error}"));

    let day = u64::try_from(ANSWER_LASTS.as_millis()).unwrap_or(u64::MAX);
    let hour = u64::try_from(FAILURE_LASTS.as_millis()).unwrap_or(u64::MAX);
    assert!(
        lasts(&page).is_some_and(|left| left > day - 60_000 && left <= day),
        "{page:?}"
    );
    assert!(
        lasts(&failed).is_some_and(|left| left > hour - 60_000 && left <= hour),
        "{failed:?}"
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_answer_of_a_server_without_previews_is_not_to_be_kept() {
    let (_app, account) = signed_in("the_answer_of_a_server_without_previews").await;

    let answer = link_preview(&account, PAGE).await;

    assert_eq!(answer, Ok(LinkPreviewAnswerData::default()));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn links_in_encrypted_rooms_are_asked_about_only_when_the_user_lets_them() {
    let (app, account) = signed_in("links_in_encrypted_rooms_are_asked_about_only").await;
    answer(&app, "/preview_url", page("Secret"));

    let refused = super::link_preview(&account, ENCRYPTED, PAGE, false).await;
    assert!(
        matches!(&refused, Err(error) if error.code == ErrorCode::Forbidden),
        "{refused:?}"
    );
    assert_eq!(asked(&app), 0);

    let allowed = super::link_preview(&account, ENCRYPTED, PAGE, true).await;
    let title = allowed
        .ok()
        .and_then(|answer| answer.preview)
        .and_then(|preview| preview.title);
    assert_eq!(title.as_deref(), Some("Secret"));
    assert_eq!(asked(&app), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn links_in_a_room_of_unknown_encryption_are_not_asked_about() {
    let (app, account) = signed_in("links_in_a_room_of_unknown_encryption").await;
    answer(&app, "/preview_url", page("Unknown"));

    for in_encrypted_rooms in [false, true] {
        let refused = super::link_preview(&account, UNSETTLED, PAGE, in_encrypted_rooms).await;
        assert!(
            matches!(&refused, Err(error) if error.code == ErrorCode::Forbidden),
            "{refused:?}"
        );
    }
    let unknown_room = super::link_preview(&account, "!nowhere:localhost", PAGE, true).await;
    assert!(
        matches!(&unknown_room, Err(error) if error.code == ErrorCode::Forbidden),
        "{unknown_room:?}"
    );

    assert_eq!(asked(&app), 0);
}
