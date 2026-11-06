//! The loopback HTTP server a browser comes back to after a login.
//!
//! Browsers open connections they never use and ask for things like the
//! favicon, so nothing but a request to the redirect path with the attempt's
//! `state` ends the wait. Connections are read side by side: an idle one must
//! not hold up the redirect behind it. The browser gets its answer only once
//! the login has an outcome, so that the page tells what really happened.

use crate::dto::BrowserLoginPage;
use crate::error::HubResult;
use std::{future::Future, io};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpStream},
    task::JoinSet,
};
use tokio_util::sync::CancellationToken;

const MAX_REQUEST_LINE_BYTES: usize = 8192;

/// Answers connections on `listener` until `finish` has dealt with the
/// redirect that carries `state` or `cancel` fires. `finish` answers `None`
/// for an attempt that was given up in the meantime. An error means that the
/// listener stopped working and no redirect can come back any more.
pub(super) async fn serve<Finish, Finishing>(
    listener: TcpListener,
    redirect_uri: url::Url,
    state: String,
    page: BrowserLoginPage,
    cancel: CancellationToken,
    finish: Finish,
) -> io::Result<()>
where
    Finish: FnOnce(url::Url) -> Finishing,
    Finishing: Future<Output = Option<HubResult<()>>>,
{
    let mut connections = JoinSet::new();
    loop {
        tokio::select! {
            () = cancel.cancelled() => return Ok(()),
            accepted = listener.accept() => {
                let (stream, _) = accepted?;
                connections.spawn(read_request_target(stream));
            }
            Some(Ok((mut stream, target))) = connections.join_next() => {
                match classify(target.as_deref(), &redirect_uri, &state) {
                    Request::Redirect(url) => {
                        let succeeded = matches!(finish(url).await, Some(Ok(())));
                        answer(&mut stream, "200 OK", &page.render(succeeded)).await;
                        return Ok(());
                    }
                    Request::ForeignState => {
                        answer(&mut stream, "400 Bad Request", &page.render(false)).await;
                    }
                    Request::Other => answer(&mut stream, "404 Not Found", "").await,
                    Request::Unused => {}
                }
            }
        }
    }
}

/// The target of the request on `stream`, or `None` when the browser closed
/// the connection without asking for anything.
async fn read_request_target(mut stream: TcpStream) -> (TcpStream, Option<String>) {
    let mut request = Vec::new();
    let mut chunk = [0u8; 1024];
    while !request.contains(&b'\n') && request.len() < MAX_REQUEST_LINE_BYTES {
        match stream.read(&mut chunk).await {
            Ok(read) if read > 0 => request.extend_from_slice(&chunk[..read]),
            _ => return (stream, None),
        }
    }
    let target = String::from_utf8_lossy(&request)
        .lines()
        .next()
        .and_then(
            |line| match line.split_whitespace().collect::<Vec<_>>()[..] {
                ["GET", target, _] => Some(target.to_owned()),
                _ => None,
            },
        )
        .unwrap_or_default();
    (stream, Some(target))
}

enum Request {
    Redirect(url::Url),
    /// A request to the redirect path that isn't this attempt's.
    ForeignState,
    Other,
    /// A connection closed without a request.
    Unused,
}

fn classify(target: Option<&str>, redirect_uri: &url::Url, state: &str) -> Request {
    let Some(target) = target else {
        return Request::Unused;
    };
    if !target.starts_with('/') {
        return Request::Other;
    }
    let Ok(url) = redirect_uri.join(target) else {
        return Request::Other;
    };
    if url.origin() != redirect_uri.origin() || url.path() != redirect_uri.path() {
        return Request::Other;
    }
    if carries_state(&url, state) {
        Request::Redirect(url)
    } else {
        Request::ForeignState
    }
}

/// Whether `url` is the answer to the attempt that was given `state`.
pub(super) fn carries_state(url: &url::Url, state: &str) -> bool {
    url.query_pairs()
        .any(|(name, value)| name == "state" && value == state)
}

async fn answer(stream: &mut TcpStream, status: &str, body: &str) {
    let response = format!(
        "HTTP/1.1 {status}\r\nContent-Type: text/html; charset=utf-8\r\n\
         Content-Length: {}\r\nConnection: close\r\n\r\n{body}",
        body.len()
    );
    let _ = stream.write_all(response.as_bytes()).await;
    let _ = stream.shutdown().await;
}

impl BrowserLoginPage {
    fn render(&self, succeeded: bool) -> String {
        let (title, message) = if succeeded {
            (&self.success_title, &self.success_message)
        } else {
            (&self.failure_title, &self.failure_message)
        };
        let title = escape_html(title);
        let message = escape_html(message);
        format!(
            "<!DOCTYPE html><html><head><meta charset=\"utf-8\">\
             <meta name=\"color-scheme\" content=\"light dark\">\
             <title>{title}</title></head>\
             <body style=\"text-align:center;font-family:sans-serif;padding:2em\">\
             <h1>{title}</h1><p>{message}</p></body></html>"
        )
    }
}

fn escape_html(text: &str) -> String {
    text.replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
}

#[cfg(test)]
#[path = "login_callback_tests.rs"]
mod tests;
