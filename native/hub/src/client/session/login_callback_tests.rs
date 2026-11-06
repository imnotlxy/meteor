//! The browser's side of the loopback server.

use super::serve;
use crate::dto::BrowserLoginPage;
use crate::error::{ErrorCode, HubError, HubResult};
use std::sync::{Arc, Mutex};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpStream},
    task::JoinHandle,
};
use tokio_util::sync::CancellationToken;

const STATE: &str = "the-state";

fn page() -> BrowserLoginPage {
    BrowserLoginPage {
        success_title: "Signed in".to_owned(),
        success_message: "All <good>".to_owned(),
        failure_title: "Not signed in".to_owned(),
        failure_message: "Try again".to_owned(),
    }
}

struct Server {
    port: u16,
    cancel: CancellationToken,
    finished_with: Arc<Mutex<Vec<url::Url>>>,
    serving: JoinHandle<std::io::Result<()>>,
}

async fn server(outcome: Option<HubResult<()>>) -> Server {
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
    let finished_with = Arc::new(Mutex::new(Vec::new()));
    let recorded = finished_with.clone();
    let serving = tokio::spawn(serve(
        listener,
        redirect_uri,
        STATE.to_owned(),
        page(),
        cancel.clone(),
        move |url| async move {
            if let Ok(mut finished) = recorded.lock() {
                finished.push(url);
            }
            outcome
        },
    ));
    Server {
        port,
        cancel,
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
    let answer = server.get(&redirect_target()).await;

    assert!(answer.starts_with("HTTP/1.1 200"), "{answer}");
    assert_eq!(server.finished_with().len(), 1);
    server.ended().await;
}

#[tokio::test]
async fn an_idle_connection_does_not_hold_up_the_redirect_behind_it() {
    let server = server(Some(Ok(()))).await;

    let idle = server.connect().await;
    let answer = server.get(&redirect_target()).await;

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
    let answer = read_answer(stream).await;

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

    let answer = server.get(&redirect_target()).await;
    assert!(answer.contains("Signed in"), "{answer}");
    server.ended().await;
}

#[tokio::test]
async fn a_failed_login_says_so_on_the_page() {
    let refused = HubError::new(ErrorCode::LoginCancelled, "denied");
    let server = server(Some(Err(refused))).await;

    let answer = server
        .get(&format!("/callback?error=access_denied&state={STATE}"))
        .await;

    assert!(answer.contains("Not signed in"), "{answer}");
    assert!(!answer.contains("<h1>Signed in"), "{answer}");
    server.ended().await;
}

#[tokio::test]
async fn an_attempt_given_up_meanwhile_is_no_success_either() {
    let server = server(None).await;

    let answer = server.get(&redirect_target()).await;

    assert!(answer.contains("Not signed in"), "{answer}");
    server.ended().await;
}

#[tokio::test]
async fn the_page_escapes_what_it_is_given() {
    let server = server(Some(Ok(()))).await;

    let answer = server.get(&redirect_target()).await;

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
