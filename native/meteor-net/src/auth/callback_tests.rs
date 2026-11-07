//! The browser's side of the loopback server.

use super::serve;
use meteor_dto::{BrowserLoginPage, ErrorCode, HubError, HubResult};
use std::sync::{Arc, Mutex};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpStream},
    sync::watch,
    task::JoinHandle,
};
use tokio_util::sync::CancellationToken;

const STATE: &str = "the-state";
const RESULT: &str = "/callback/result";

fn page() -> BrowserLoginPage {
    BrowserLoginPage {
        finishing_title: "Almost there".to_owned(),
        success_title: "Signed in".to_owned(),
        success_message: "All <good>".to_owned(),
        failure_title: "Not signed in".to_owned(),
        failure_message: "Try again".to_owned(),
    }
}

struct Server {
    port: u16,
    cancel: CancellationToken,
    release: CancellationToken,
    finished_with: Arc<Mutex<Vec<url::Url>>>,
    serving: JoinHandle<std::io::Result<()>>,
}

async fn server(outcome: Option<HubResult<()>>) -> Server {
    let (_, never_waited_on) = watch::channel(true);
    server_holding_outcome(outcome, never_waited_on).await
}

/// Like [`server`], with the outcome only there once `released`.
async fn server_holding_outcome(
    outcome: Option<HubResult<()>>,
    mut released: watch::Receiver<bool>,
) -> Server {
    let listener = match TcpListener::bind("127.0.0.1:0").await {
        Ok(listener) => listener,
        Err(error) => panic!("binding failed: {error}"),
    };
    let port = match listener.local_addr() {
        Ok(address) => address.port(),
        Err(error) => panic!("no address: {error}"),
    };
    let redirect_uri = match url::Url::parse(&format!("http://127.0.0.1:{port}/callback")) {
        Ok(url) => url,
        Err(error) => panic!("{error}"),
    };
    let cancel = CancellationToken::new();
    let release = CancellationToken::new();
    let finished_with = Arc::new(Mutex::new(Vec::new()));
    let recorded = finished_with.clone();
    let serving = tokio::spawn(serve(
        listener,
        redirect_uri,
        STATE.to_owned(),
        page(),
        cancel.clone(),
        release.clone(),
        move |url| async move {
            if let Ok(mut finished) = recorded.lock() {
                finished.push(url);
            }
            let _ = released.wait_for(|released| *released).await;
            outcome
        },
    ));
    Server {
        port,
        cancel,
        release,
        finished_with,
        serving,
    }
}

impl Server {
    async fn connect(&self) -> TcpStream {
        match TcpStream::connect(("127.0.0.1", self.port)).await {
            Ok(stream) => stream,
            Err(error) => panic!("connecting failed: {error}"),
        }
    }

    async fn get(&self, target: &str) -> String {
        let mut stream = self.connect().await;
        send(&mut stream, target).await;
        read_answer(stream).await
    }

    /// Comes back with the redirect at `target` and on as its page says.
    async fn come_back(&self, target: &str) -> String {
        let finishing = self.get(target).await;
        assert!(finishing.contains(RESULT), "{finishing}");
        self.get(RESULT).await
    }

    fn finished_with(&self) -> Vec<url::Url> {
        match self.finished_with.lock() {
            Ok(finished) => finished.clone(),
            Err(error) => panic!("{error}"),
        }
    }

    async fn ended(self) {
        match self.serving.await {
            Ok(Ok(())) => {}
            other => panic!("the server failed: {other:?}"),
        }
    }
}

async fn send(stream: &mut TcpStream, target: &str) {
    let request = format!("GET {target} HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n");
    if let Err(error) = stream.write_all(request.as_bytes()).await {
        panic!("sending failed: {error}");
    }
}

async fn read_answer(mut stream: TcpStream) -> String {
    let mut answer = String::new();
    if let Err(error) = stream.read_to_string(&mut answer).await {
        panic!("reading failed: {error}");
    }
    answer
}

fn redirect_target() -> String {
    format!("/callback?code=code&state={STATE}")
}

#[tokio::test]
async fn a_connection_closed_without_a_request_leaves_the_wait_alone() {
    let server = server(Some(Ok(()))).await;

    drop(server.connect().await);
    let answer = server.come_back(&redirect_target()).await;

    assert!(answer.starts_with("HTTP/1.1 200"), "{answer}");
    assert_eq!(server.finished_with().len(), 1);
    server.ended().await;
}

#[tokio::test]
async fn an_idle_connection_does_not_hold_up_the_redirect_behind_it() {
    let server = server(Some(Ok(()))).await;

    let idle = server.connect().await;
    let answer = server.come_back(&redirect_target()).await;

    assert!(answer.contains("Signed in"), "{answer}");
    drop(idle);
    server.ended().await;
}

#[tokio::test]
async fn a_request_arriving_in_pieces_is_read_to_its_end() {
    let server = server(Some(Ok(()))).await;

    let mut stream = server.connect().await;
    let line = format!("GET {} HTTP/1.1\r\n\r\n", redirect_target());
    let (first, second) = line.split_at(7);
    for piece in [first, second] {
        if let Err(error) = stream.write_all(piece.as_bytes()).await {
            panic!("sending failed: {error}");
        }
        if let Err(error) = stream.flush().await {
            panic!("flushing failed: {error}");
        }
        tokio::task::yield_now().await;
    }
    let finishing = read_answer(stream).await;
    assert!(finishing.contains(RESULT), "{finishing}");
    let answer = server.get(RESULT).await;

    assert!(answer.contains("Signed in"), "{answer}");
    server.ended().await;
}

#[tokio::test]
async fn other_requests_get_an_answer_and_the_wait_goes_on() {
    let server = server(Some(Ok(()))).await;

    let favicon = server.get("/favicon.ico").await;
    let foreign = server.get("/callback?code=code&state=other").await;
    let no_state = server.get("/callback?code=code").await;

    assert!(favicon.starts_with("HTTP/1.1 404"), "{favicon}");
    assert!(foreign.starts_with("HTTP/1.1 400"), "{foreign}");
    assert!(foreign.contains("Not signed in"), "{foreign}");
    assert!(no_state.starts_with("HTTP/1.1 400"), "{no_state}");
    assert!(server.finished_with().is_empty());

    let answer = server.come_back(&redirect_target()).await;
    assert!(answer.contains("Signed in"), "{answer}");
    server.ended().await;
}

#[tokio::test]
async fn a_failed_login_says_so_on_the_page() {
    let refused = HubError::new(ErrorCode::LoginCancelled, "denied");
    let server = server(Some(Err(refused))).await;

    let answer = server
        .come_back(&format!("/callback?error=access_denied&state={STATE}"))
        .await;

    assert!(answer.contains("Not signed in"), "{answer}");
    assert!(!answer.contains("<h1>Signed in"), "{answer}");
    server.ended().await;
}

#[tokio::test]
async fn an_attempt_given_up_meanwhile_is_no_success_either() {
    let server = server(None).await;

    let answer = server.come_back(&redirect_target()).await;

    assert!(answer.contains("Not signed in"), "{answer}");
    server.ended().await;
}

#[tokio::test]
async fn the_page_escapes_what_it_is_given() {
    let server = server(Some(Ok(()))).await;

    let answer = server.come_back(&redirect_target()).await;

    assert!(answer.contains("All &lt;good&gt;"), "{answer}");
    server.ended().await;
}

#[tokio::test]
async fn cancelling_closes_the_port() {
    let server = server(Some(Ok(()))).await;
    let port = server.port;

    server.cancel.cancel();
    server.ended().await;

    assert!(TcpStream::connect(("127.0.0.1", port)).await.is_err());
}

fn assert_kept_by_nobody(answer: &str) {
    assert!(answer.contains("Cache-Control: no-store\r\n"), "{answer}");
    assert!(
        answer.contains("Referrer-Policy: no-referrer\r\n"),
        "{answer}"
    );
}

#[tokio::test]
async fn the_browser_is_sent_on_from_the_token_before_the_login_has_an_outcome() {
    let (release, released) = watch::channel(false);
    let server = server_holding_outcome(Some(Ok(())), released).await;

    let finishing = server
        .get(&format!("/callback?loginToken=secret&state={STATE}"))
        .await;

    assert!(finishing.starts_with("HTTP/1.1 200"), "{finishing}");
    assert!(finishing.contains("Almost there"), "{finishing}");
    assert!(
        finishing.contains(&format!("history.replaceState(null,'','{RESULT}')")),
        "{finishing}"
    );
    assert!(
        finishing.contains(&format!("content=\"0;url={RESULT}\"")),
        "{finishing}"
    );
    assert!(!finishing.contains("secret"), "{finishing}");
    assert_kept_by_nobody(&finishing);

    let _ = release.send(true);
    let answer = server.get(RESULT).await;
    assert!(answer.contains("Signed in"), "{answer}");
    server.ended().await;
}

#[tokio::test]
async fn the_result_address_answers_once_the_outcome_is_there() {
    for (outcome, page) in [
        (Some(Ok(())), "Signed in"),
        (
            Some(Err(HubError::new(ErrorCode::Forbidden, "refused"))),
            "Not signed in",
        ),
    ] {
        let (release, released) = watch::channel(false);
        let server = server_holding_outcome(outcome, released).await;
        server.get(&redirect_target()).await;

        let mut asking = server.connect().await;
        send(&mut asking, RESULT).await;
        while server.finished_with().is_empty() {
            tokio::task::yield_now().await;
        }
        let _ = release.send(true);
        let answer = read_answer(asking).await;

        assert!(answer.contains(page), "{answer}");
        assert!(answer.contains("history.replaceState"), "{answer}");
        assert_kept_by_nobody(&answer);
        server.ended().await;
    }
}

#[tokio::test]
async fn the_state_counts_only_as_the_state_and_only_at_this_address() {
    let server = server(Some(Ok(()))).await;

    let misplaced = server.get(&format!("/callback?code={STATE}")).await;
    let elsewhere = server
        .get(&format!(
            "//elsewhere.example/callback?code=code&state={STATE}"
        ))
        .await;

    assert!(misplaced.starts_with("HTTP/1.1 400"), "{misplaced}");
    assert!(elsewhere.starts_with("HTTP/1.1 404"), "{elsewhere}");
    assert!(server.finished_with().is_empty());
    server.cancel.cancel();
    server.ended().await;
}

#[tokio::test]
async fn a_page_for_a_foreign_redirect_is_kept_by_nobody_either() {
    let server = server(Some(Ok(()))).await;

    let foreign = server.get("/callback?loginToken=secret&state=other").await;

    assert!(foreign.contains("history.replaceState"), "{foreign}");
    assert_kept_by_nobody(&foreign);
    server.cancel.cancel();
    server.ended().await;
}

#[tokio::test]
async fn the_result_address_means_nothing_before_the_redirect() {
    let server = server(Some(Ok(()))).await;

    let answer = server.get(RESULT).await;

    assert!(answer.starts_with("HTTP/1.1 404"), "{answer}");
    assert!(server.finished_with().is_empty());
    server.cancel.cancel();
    server.ended().await;
}

#[tokio::test]
async fn cancelling_during_the_exchange_still_tells_the_browser_how_it_went() {
    let (release, released) = watch::channel(false);
    let server = server_holding_outcome(None, released).await;
    server.get(&redirect_target()).await;
    let mut asking = server.connect().await;
    send(&mut asking, RESULT).await;

    server.cancel.cancel();
    let _ = release.send(true);
    let answer = read_answer(asking).await;

    assert!(answer.contains("Not signed in"), "{answer}");
    server.ended().await;
}

#[tokio::test]
async fn a_browser_that_never_asks_keeps_the_port_only_until_released() {
    let server = server(Some(Ok(()))).await;
    server.get(&redirect_target()).await;
    while server.finished_with().is_empty() {
        tokio::task::yield_now().await;
    }
    let port = server.port;

    server.release.cancel();
    server.ended().await;

    assert!(TcpStream::connect(("127.0.0.1", port)).await.is_err());
}
