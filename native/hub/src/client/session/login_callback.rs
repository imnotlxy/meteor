//! The loopback HTTP server a browser comes back to after a login.
//!
//! Browsers open connections they never use and ask for things like the
//! favicon, so nothing but a request to the redirect path with the attempt's
//! `state` ends the wait. Connections are read side by side: an idle one must
//! not hold up the redirect behind it.
//!
//! The redirect's URL carries what signs in, and exchanging that can take a
//! while, so the browser is sent on at once: to the result address, which
//! holds nothing secret and answers once the login has an outcome, so that
//! the page tells what really happened. Nothing here is kept by the browser
//! or passed on to other sites.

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

/// Answers connections on `listener` until the browser has seen the outcome
/// of the redirect that carries `state`, or `cancel` fires while it hasn't
/// come. `finish` answers `None` for an attempt that was given up in the
/// meantime, and has to run to its end from then on, whatever fires. A browser
/// that never asks for the outcome keeps the port until `release` fires. An
/// error means that the listener stopped working.
pub(super) async fn serve<Finish, Finishing>(
    listener: TcpListener,
    redirect_uri: url::Url,
    state: String,
    page: BrowserLoginPage,
    cancel: CancellationToken,
    release: CancellationToken,
    finish: Finish,
) -> io::Result<()>
where
    Finish: FnOnce(url::Url) -> Finishing,
    Finishing: Future<Output = Option<HubResult<()>>>,
{
    let mut connections = JoinSet::new();
    let redirect = loop {
        tokio::select! {
            () = cancel.cancelled() => return Ok(()),
            accepted = listener.accept() => {
                let (stream, _) = accepted?;
                connections.spawn(read_request_target(stream));
            }
            Some(Ok((mut stream, target))) = connections.join_next() => {
                match classify(target.as_deref(), &redirect_uri, &state) {
                    Request::Redirect(url) => {
                        let finishing = page.render_finishing(&result_path(&redirect_uri));
                        answer(&mut stream, "200 OK", &finishing).await;
                        break url;
                    }
                    Request::ForeignState => {
                        answer(&mut stream, "400 Bad Request", &page.render(false)).await;
                    }
                    Request::Result | Request::Other => {
                        answer(&mut stream, "404 Not Found", "").await;
                    }
                    Request::Unused => {}
                }
            }
        }
    };

    let finishing = finish(redirect);
    tokio::pin!(finishing);
    let mut succeeded = None;
    let mut waiting = Vec::new();
    loop {
        tokio::select! {
            () = release.cancelled(), if succeeded.is_some() => return Ok(()),
            outcome = &mut finishing, if succeeded.is_none() => {
                let outcome = matches!(outcome, Some(Ok(())));
                succeeded = Some(outcome);
                if !waiting.is_empty() {
                    for mut stream in waiting {
                        answer(&mut stream, "200 OK", &page.render(outcome)).await;
                    }
                    return Ok(());
                }
            }
            accepted = listener.accept() => {
                let (stream, _) = accepted?;
                connections.spawn(read_request_target(stream));
            }
            Some(Ok((mut stream, target))) = connections.join_next() => {
                match classify(target.as_deref(), &redirect_uri, &state) {
                    // The redirect again is the browser going back to it.
                    Request::Result | Request::Redirect(_) => match succeeded {
                        Some(outcome) => {
                            answer(&mut stream, "200 OK", &page.render(outcome)).await;
                            return Ok(());
                        }
                        None => waiting.push(stream),
                    },
                    Request::ForeignState | Request::Other => {
                        answer(&mut stream, "404 Not Found", "").await;
                    }
                    Request::Unused => {}
                }
            }
        }
    }
}

fn result_path(redirect_uri: &url::Url) -> String {
    format!("{}/result", redirect_uri.path())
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
    /// The browser asking how the login went.
    Result,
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
    if url.origin() != redirect_uri.origin() {
        return Request::Other;
    }
    if url.path() == result_path(redirect_uri) {
        return Request::Result;
    }
    if url.path() != redirect_uri.path() {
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
         Cache-Control: no-store\r\nReferrer-Policy: no-referrer\r\n\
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
        html_page(
            "<script>history.replaceState(null,'',location.pathname)</script>",
            title,
            message,
        )
    }

    /// Takes the secrets out of the address first thing, and goes on to
    /// `result_path`, with or without scripts.
    fn render_finishing(&self, result_path: &str) -> String {
        html_page(
            &format!(
                "<script>history.replaceState(null,'','{result_path}');\
                 location.replace('{result_path}')</script>\
                 <noscript><meta http-equiv=\"refresh\" content=\"0;url={result_path}\">\
                 </noscript>"
            ),
            &self.finishing_title,
            "",
        )
    }
}

fn html_page(head: &str, title: &str, message: &str) -> String {
    let title = escape_html(title);
    let message = escape_html(message);
    format!(
        "<!DOCTYPE html><html><head><meta charset=\"utf-8\">{head}\
         <meta name=\"color-scheme\" content=\"light dark\">\
         <title>{title}</title></head>\
         <body style=\"text-align:center;font-family:sans-serif;padding:2em\">\
         <h1>{title}</h1><p>{message}</p></body></html>"
    )
}

fn escape_html(text: &str) -> String {
    text.replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
}

#[cfg(test)]
#[path = "login_callback_tests.rs"]
mod tests;
