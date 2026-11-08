//! A homeserver a test scripts request by request, for what no real server
//! does on demand: answers held at a chosen moment, failures, and tokens
//! going bad.

use serde_json::Value;
use std::{
    sync::{
        Arc, Mutex, MutexGuard, RwLock,
        atomic::{AtomicU64, Ordering},
    },
    time::Duration,
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpStream},
    sync::{oneshot, watch},
    task::JoinHandle,
};

type Answer = dyn Fn(&str, Option<&str>, &[u8]) -> Route + Send + Sync;

/// The answer to one request.
#[derive(Clone)]
pub struct Route {
    pub status: &'static str,
    pub body: String,
    /// Further headers of the answer.
    pub headers: Vec<(&'static str, String)>,
    pub delay: Duration,
    /// Keeps this one answer back, for what [`Requests::hold`] can't tell
    /// from the request line.
    pub held: Option<HeldAnswers>,
    /// Closes the connection instead of answering.
    pub hangs_up: bool,
}

impl Route {
    /// A `200 OK` carrying `body`.
    pub fn ok(body: Value) -> Self {
        Self::with_status("200 OK", body)
    }

    /// Any other answer carrying `body`.
    pub fn with_status(status: &'static str, body: Value) -> Self {
        Self {
            status,
            body: body.to_string(),
            headers: Vec::new(),
            delay: Duration::ZERO,
            held: None,
            hangs_up: false,
        }
    }

    /// No answer at all, as when the connection breaks.
    pub fn hang_up() -> Self {
        Self {
            hangs_up: true,
            ..Self::with_status("500 Internal Server Error", Value::Null)
        }
    }

    /// An answer whose body is no JSON, like the error page of a proxy.
    pub fn page(status: &'static str, page: &str) -> Self {
        Self {
            body: page.to_owned(),
            ..Self::with_status(status, Value::Null)
        }
    }

    /// A `307`, which takes the request along with its body to `location`.
    pub fn redirect_to(location: &str) -> Self {
        Self::page("307 Temporary Redirect", "").with_header("location", location)
    }

    pub fn with_header(mut self, name: &'static str, value: &str) -> Self {
        self.headers.push((name, value.to_owned()));
        self
    }

    /// This answer, kept back until `held` is released.
    pub fn held_by(self, held: &HeldAnswers) -> Self {
        Self {
            held: Some(held.clone()),
            ..self
        }
    }
}

/// The request lines and bodies a test homeserver received.
#[derive(Clone, Default)]
pub struct Requests {
    received: Arc<Mutex<Vec<RecordedRequest>>>,
    held: Arc<Mutex<Vec<(String, HeldAnswers)>>>,
    /// Counts the listeners, see [`Self::start_over`]: only connections the
    /// latest one took get answers.
    generation: Arc<AtomicU64>,
    /// Held to read while a request is answered, and to write while starting
    /// over, so that no answer straddles the two.
    answering: Arc<RwLock<()>>,
    listening: Arc<Mutex<Option<Listening>>>,
}

/// The listener taking connections now.
struct Listening {
    answer: Arc<Answer>,
    stop: oneshot::Sender<()>,
    accepting: JoinHandle<()>,
}

/// Answers kept from the client until a test releases them, which also shows
/// whether the client hung up on them in the meantime.
#[derive(Clone)]
pub struct HeldAnswers {
    arrived: watch::Sender<bool>,
    released: watch::Sender<bool>,
    hung_up: watch::Sender<bool>,
}

impl Default for HeldAnswers {
    fn default() -> Self {
        Self {
            arrived: watch::channel(false).0,
            released: watch::channel(false).0,
            hung_up: watch::channel(false).0,
        }
    }
}

impl HeldAnswers {
    pub fn release(&self) {
        self.released.send_replace(true);
    }

    /// Returns once a request is being held.
    pub async fn until_arrived(&self) {
        let mut arrived = self.arrived.subscribe();
        let seen = arrived.wait_for(|arrived| *arrived).await.is_ok();
        assert!(seen, "the held answers went away");
    }

    pub async fn until_hung_up(&self) {
        let mut hung_up = self.hung_up.subscribe();
        let seen = hung_up.wait_for(|hung_up| *hung_up).await.is_ok();
        assert!(seen, "the held answers went away");
    }

    /// Returns whether the client is still there to get its answer.
    async fn wait(&self, stream: &TcpStream) -> bool {
        self.arrived.send_replace(true);
        let mut released = self.released.subscribe();
        let mut next_byte = [0];
        tokio::select! {
            _ = released.wait_for(|released| *released) => true,
            _ = stream.peek(&mut next_byte) => {
                self.hung_up.send_replace(true);
                false
            }
        }
    }
}

struct RecordedRequest {
    line: String,
    body: Vec<u8>,
}

fn locked<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

impl Requests {
    /// Keeps back the answers to requests whose line contains `fragment`.
    pub fn hold(&self, fragment: &str) -> HeldAnswers {
        let held = HeldAnswers::default();
        locked(&self.held).push((fragment.to_owned(), held.clone()));
        held
    }

    fn held(&self, line: &str) -> Option<HeldAnswers> {
        locked(&self.held)
            .iter()
            .find(|(fragment, _)| line.contains(fragment))
            .map(|(_, held)| held.clone())
    }

    /// Every request line, in the order they arrived.
    pub fn lines(&self) -> Vec<String> {
        locked(&self.received)
            .iter()
            .map(|request| request.line.clone())
            .collect()
    }

    /// How many request lines contain `fragment`.
    pub fn count(&self, fragment: &str) -> usize {
        locked(&self.received)
            .iter()
            .filter(|request| request.line.contains(fragment))
            .count()
    }

    /// Whether a request line contains `fragment`.
    pub fn has(&self, fragment: &str) -> bool {
        self.count(fragment) > 0
    }

    /// The JSON body of the latest request whose line contains `fragment`.
    pub fn json_body(&self, fragment: &str) -> Option<Value> {
        locked(&self.received)
            .iter()
            .rev()
            .find(|request| request.line.contains(fragment))
            .and_then(|request| serde_json::from_slice(&request.body).ok())
    }

    /// The JSON bodies of every request whose line contains `fragment`, in
    /// the order they arrived.
    pub fn json_bodies(&self, fragment: &str) -> Vec<Value> {
        locked(&self.received)
            .iter()
            .filter(|request| request.line.contains(fragment))
            .filter_map(|request| serde_json::from_slice(&request.body).ok())
            .collect()
    }

    /// The body of the latest request whose line contains `fragment`, as text.
    pub fn text_body(&self, fragment: &str) -> Option<String> {
        locked(&self.received)
            .iter()
            .rev()
            .find(|request| request.line.contains(fragment))
            .map(|request| String::from_utf8_lossy(&request.body).into_owned())
    }

    /// How many requests came in so far.
    pub fn received(&self) -> usize {
        locked(&self.received).len()
    }

    /// Goes back to when [`Self::received`] was `kept`: the requests since are
    /// forgotten, and the server moves to a new listener, whose URL this
    /// returns. Clients of what came before can't reach it: the old listener
    /// is closed by the time this returns, which drops the connections it
    /// hadn't taken yet, and those it took get no more answers.
    pub async fn start_over(&self, kept: usize) -> String {
        let (listener, url) = bound_listener().await;
        let previous = {
            let _no_answers = self
                .answering
                .write()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            locked(&self.received).truncate(kept);
            self.generation.fetch_add(1, Ordering::SeqCst);
            let Some(previous) = locked(&self.listening).take() else {
                panic!("the server isn't listening");
            };
            self.listen_on(listener, previous.answer.clone());
            previous
        };
        let _ = previous.stop.send(());
        if let Err(error) = previous.accepting.await {
            panic!("the old listener failed: {error}");
        }
        url
    }

    fn listen_on(&self, listener: TcpListener, answer: Arc<Answer>) {
        let (stop, stopped) = oneshot::channel();
        let accepting = tokio::spawn(accept(
            listener,
            stopped,
            self.clone(),
            answer.clone(),
            self.generation.load(Ordering::SeqCst),
        ));
        *locked(&self.listening) = Some(Listening {
            answer,
            stop,
            accepting,
        });
    }

    /// `answer`'s route for a request on a connection of the listener of
    /// `generation`, recorded, or `None` for a listener before
    /// [`Self::start_over`].
    fn answer_on(
        &self,
        generation: u64,
        request: Request,
        answer: &Answer,
    ) -> Option<(Route, String)> {
        let _answering = self
            .answering
            .read()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        if generation != self.generation.load(Ordering::SeqCst) {
            return None;
        }
        let route = answer(
            &request.line,
            request.access_token.as_deref(),
            &request.body,
        );
        self.record(&request.line, request.body);
        Some((route, request.line))
    }

    fn record(&self, line: &str, body: Vec<u8>) {
        locked(&self.received).push(RecordedRequest {
            line: line.to_owned(),
            body,
        });
    }
}

async fn bound_listener() -> (TcpListener, String) {
    let listener = match TcpListener::bind("127.0.0.1:0").await {
        Ok(listener) => listener,
        Err(error) => panic!("binding the test server failed: {error}"),
    };
    let url = match listener.local_addr() {
        Ok(address) => format!("http://{address}"),
        Err(error) => panic!("the test server has no address: {error}"),
    };
    (listener, url)
}

/// A server `answer` scripts, given each request's line, access token and
/// body. Returns its URL, and what it received.
pub async fn scripted_server(
    answer: impl Fn(&str, Option<&str>, &[u8]) -> Route + Send + Sync + 'static,
) -> (String, Requests) {
    let (listener, url) = bound_listener().await;
    let requests = Requests::default();
    requests.listen_on(listener, Arc::new(answer));
    (url, requests)
}

/// Takes `listener`'s connections until `stopped`, and closes it then.
async fn accept(
    listener: TcpListener,
    mut stopped: oneshot::Receiver<()>,
    recorded: Requests,
    answer: Arc<Answer>,
    generation: u64,
) {
    loop {
        let mut stream = tokio::select! {
            _ = &mut stopped => return,
            accepted = listener.accept() => match accepted {
                Ok((stream, _)) => stream,
                Err(_) => return,
            },
        };
        let recorded = recorded.clone();
        let answer = answer.clone();
        tokio::spawn(async move {
            let mut buffer = Vec::new();
            while let Some(request) = read_request_with_token(&mut stream, &mut buffer).await {
                let Some((route, line)) = recorded.answer_on(generation, request, &*answer) else {
                    return;
                };
                let held = route.held.clone().or(recorded.held(&line));
                if let Some(held) = held
                    && !held.wait(&stream).await
                {
                    return;
                }
                tokio::time::sleep(route.delay).await;
                if route.hangs_up {
                    return;
                }
                let headers: String = route
                    .headers
                    .iter()
                    .map(|(name, value)| format!("{name}: {value}\r\n"))
                    .collect();
                let response = format!(
                    "HTTP/1.1 {}\r\ncontent-type: application/json\r\n{headers}content-length: {}\r\n\r\n{}",
                    route.status,
                    route.body.len(),
                    route.body
                );
                if stream.write_all(response.as_bytes()).await.is_err() {
                    return;
                }
            }
        });
    }
}

/// A web server that knows nothing of Matrix: `answer` gets each request line
/// and gives a status and page. Returns its URL.
pub async fn plain_http_server(
    answer: impl Fn(&str) -> (&'static str, String) + Send + Sync + 'static,
) -> String {
    let (listener, url) = bound_listener().await;
    let answer = Arc::new(answer);
    tokio::spawn(async move {
        while let Ok((mut stream, _)) = listener.accept().await {
            let answer = answer.clone();
            tokio::spawn(async move {
                let mut buffer = vec![0; 8192];
                let Ok(read) = stream.read(&mut buffer).await else {
                    return;
                };
                let request = String::from_utf8_lossy(&buffer[..read]);
                let (status, body) = answer(request.lines().next().unwrap_or_default());
                let response = format!(
                    "HTTP/1.1 {status}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                    body.len()
                );
                let _ = stream.write_all(response.as_bytes()).await;
            });
        }
    });
    url
}

/// Reads one request and returns its request line and body.
pub async fn read_request(
    stream: &mut TcpStream,
    buffer: &mut Vec<u8>,
) -> Option<(String, Vec<u8>)> {
    let request = read_request_with_token(stream, buffer).await?;
    Some((request.line, request.body))
}

struct Request {
    line: String,
    access_token: Option<String>,
    body: Vec<u8>,
}

const TLS_HANDSHAKE_RECORD: u8 = 0x16;

async fn read_request_with_token(stream: &mut TcpStream, buffer: &mut Vec<u8>) -> Option<Request> {
    let mut chunk = [0u8; 4096];
    let header_end = loop {
        if let Some(position) = buffer.windows(4).position(|window| window == b"\r\n\r\n") {
            break position + 4;
        }
        let read = stream.read(&mut chunk).await.ok()?;
        if read == 0 {
            return None;
        }
        buffer.extend_from_slice(&chunk[..read]);
        // No TLS here: hanging up fails the handshake at once.
        if buffer.first() == Some(&TLS_HANDSHAKE_RECORD) {
            return None;
        }
    };
    let headers = String::from_utf8_lossy(&buffer[..header_end]).to_string();
    let header = |wanted: &str| {
        headers.lines().find_map(|line| {
            let (name, value) = line.split_once(':')?;
            name.eq_ignore_ascii_case(wanted)
                .then(|| value.trim().to_owned())
        })
    };
    let content_length = header("content-length")
        .and_then(|value| value.parse::<usize>().ok())
        .unwrap_or(0);
    let access_token =
        header("authorization").and_then(|value| value.strip_prefix("Bearer ").map(str::to_owned));
    let line = headers.lines().next()?.to_owned();
    while buffer.len() < header_end + content_length {
        let read = stream.read(&mut chunk).await.ok()?;
        if read == 0 {
            return None;
        }
        buffer.extend_from_slice(&chunk[..read]);
    }
    let body = buffer[header_end..header_end + content_length].to_vec();
    buffer.drain(..header_end + content_length);
    Some(Request {
        line,
        access_token,
        body,
    })
}
