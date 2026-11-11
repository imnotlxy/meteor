//! What [`Requests::start_over`] and
//! [`Requests::turn_away_earlier_connections`] leave the clients from before
//! them: no answer, whether the server had taken their connection yet or not.
//!
//! [`Requests::start_over`]: super::Requests::start_over
//! [`Requests::turn_away_earlier_connections`]: super::Requests::turn_away_earlier_connections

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

#[tokio::test]
async fn a_connection_taken_before_turning_away_gets_no_more_answers() {
    let (url, requests) = scripted_server(|_, _, _| Route::ok(json!({}))).await;
    let mut stream = must(TcpStream::connect(address(&url)).await);
    answered(&mut stream).await;

    requests.turn_away_earlier_connections().await;
    must(stream.write_all(REQUEST).await);

    assert_eq!(first_bytes(&mut stream).await, "");
    assert_eq!(requests.received(), 1);
    let mut stream = must(TcpStream::connect(address(&url)).await);
    answered(&mut stream).await;
    assert_eq!(requests.received(), 2);
}

/// Like [`a_connection_waiting_to_be_taken_when_starting_over_is_never_answered`],
/// at the same URL.
#[tokio::test]
async fn a_connection_waiting_to_be_taken_when_turning_away_is_never_answered() {
    let (url, requests) = scripted_server(|_, _, _| Route::ok(json!({}))).await;
    let mut waiting = must(std::net::TcpStream::connect(address(&url)));
    must(waiting.write_all(REQUEST));

    requests.turn_away_earlier_connections().await;

    must(waiting.set_nonblocking(true));
    let mut waiting = must(TcpStream::from_std(waiting));
    assert_eq!(first_bytes(&mut waiting).await, "");
    assert_eq!(requests.received(), 0);
    let mut stream = must(TcpStream::connect(address(&url)).await);
    answered(&mut stream).await;
    assert_eq!(requests.received(), 1);
}

#[tokio::test]
async fn a_late_request_is_taken_in_once_released() {
    let (url, requests) = scripted_server(|_, _, _| Route::ok(json!({}))).await;
    let late = requests.take_in_late("/versions");
    let mut stream = must(TcpStream::connect(address(&url)).await);
    must(stream.write_all(REQUEST).await);

    late.until_arrived().await;
    assert_eq!(requests.received(), 0);
    late.release();
    late.until_taken_in().await;

    assert_eq!(requests.received(), 1);
}
