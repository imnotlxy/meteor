//! What [`Requests::start_over`] leaves the clients from before it: no
//! answer, whether the server had taken their connection yet or not.
//!
//! [`Requests::start_over`]: super::Requests::start_over

use super::server::{Route, scripted_server};
use serde_json::json;
use std::io::Write;
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpStream,
};

const REQUEST: &[u8] = b"GET /_matrix/client/versions HTTP/1.1\r\nhost: test\r\n\r\n";
const BODY: &[u8] = b"{}";

fn address(url: &str) -> &str {
    url.trim_start_matches("http://")
}

fn must<T, E: std::fmt::Display>(result: Result<T, E>) -> T {
    match result {
        Ok(value) => value,
        Err(error) => panic!("{error}"),
    }
}

async fn answered(stream: &mut TcpStream) {
    must(stream.write_all(REQUEST).await);
    let mut answer = Vec::new();
    let mut chunk = [0; 1024];
    while !answer.ends_with(BODY) {
        let read = must(stream.read(&mut chunk).await);
        assert!(read > 0, "the server hung up instead of answering");
        answer.extend_from_slice(&chunk[..read]);
    }
}

/// What the server sends before it closes or resets `stream`.
async fn first_bytes(stream: &mut TcpStream) -> String {
    let mut chunk = [0; 1024];
    match stream.read(&mut chunk).await {
        Ok(read) => String::from_utf8_lossy(&chunk[..read]).into_owned(),
        Err(_) => String::new(),
    }
}

#[tokio::test]
async fn a_connection_taken_before_starting_over_gets_no_more_answers() {
    let (url, requests) = scripted_server(|_, _, _| Route::ok(json!({}))).await;
    let mut stream = must(TcpStream::connect(address(&url)).await);
    answered(&mut stream).await;

    requests.start_over(0).await;
    must(stream.write_all(REQUEST).await);

    assert_eq!(first_bytes(&mut stream).await, "");
    assert_eq!(requests.received(), 0);
}

/// The test runs on one thread, so the server can't take the connection
/// before [`Requests::start_over`] lets it run: the request waits in the
/// listener's queue, as one of a client killed a moment before does.
///
/// [`Requests::start_over`]: super::Requests::start_over
#[tokio::test]
async fn a_connection_waiting_to_be_taken_when_starting_over_is_never_answered() {
    let (url, requests) = scripted_server(|_, _, _| Route::ok(json!({}))).await;
    let mut waiting = must(std::net::TcpStream::connect(address(&url)));
    must(waiting.write_all(REQUEST));

    let moved_to = requests.start_over(0).await;

    must(waiting.set_nonblocking(true));
    let mut waiting = must(TcpStream::from_std(waiting));
    assert_eq!(first_bytes(&mut waiting).await, "");
    assert!(
        TcpStream::connect(address(&url)).await.is_err(),
        "the old listener still takes connections"
    );
    assert_eq!(requests.received(), 0);

    assert_ne!(moved_to, url);
    let mut stream = must(TcpStream::connect(address(&moved_to)).await);
    answered(&mut stream).await;
    assert_eq!(requests.received(), 1);
}
