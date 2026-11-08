//! The protocol of `PROTOCOL.md`, run against a build of `meteor-headless`
//! from the outside. "Testing" there tells how to run which group.
//!
//! - `shell` holds for every build.
//! - `stub` is what a build says about what it does not have yet. A command
//!   leaves it when it gets ported.
//! - `integration` needs a build that signs in. It is ignored unless asked for
//!   and fails rather than passes without what it needs, the homeserver of
//!   `METEOR_HEADLESS_HOMESERVER` and `METEOR_HEADLESS_USERS`
//!   (`name:password,name:password`).
//!
//! `METEOR_HEADLESS_BIN` picks the build, by default the one of this workspace.

#![cfg(unix)]

use meteor_net::testing::{ScratchDir, scratch_dir};
use serde_json::{Value, json};
use std::collections::VecDeque;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::Path;
use std::process::{Child, ChildStdin, Command, ExitStatus, Stdio};
use std::sync::mpsc::{Receiver, Sender, channel};

const PROTOCOL_VERSION: u64 = 4;
/// What a build from before `start_sync` says, which still has to run here.
const LAST_VERSION_SYNCING_BY_ITSELF: u64 = 2;

struct Homeserver {
    url: String,
    users: Vec<(String, String)>,
}

fn required_env(name: &str) -> String {
    match std::env::var(name) {
        Ok(value) if !value.is_empty() => value,
        _ => panic!("the integration tests need {name}, see \"Testing\" in PROTOCOL.md"),
    }
}

fn homeserver() -> Homeserver {
    let url = required_env("METEOR_HEADLESS_HOMESERVER");
    let users = required_env("METEOR_HEADLESS_USERS");
    let users: Vec<_> = users
        .split(',')
        .filter_map(|user| user.split_once(':'))
        .map(|(name, password)| (name.to_owned(), password.to_owned()))
        .collect();
    assert!(users.len() >= 2, "METEOR_HEADLESS_USERS names two users");
    Homeserver { url, users }
}

/// What a client logs on stderr about how it copes, and what a test does about
/// it. None of it is protocol, but it is how a test learns that a process
/// reached a state in which, by design, it says nothing on stdout.
#[derive(Debug, PartialEq)]
enum Progress {
    Saturated(u64),
    Resumed(u64),
    Abandoned(u64),
    AllCommandsWritten,
}

impl Progress {
    fn in_log(line: &str) -> Option<Self> {
        let line = line.strip_prefix("meteor-headless: ")?;
        let count = |text: &str| text.split(' ').find_map(|word| word.parse().ok());
        match line.split(' ').next()? {
            "saturated" => count(line).map(Self::Saturated),
            "resumed" => count(line).map(Self::Resumed),
            "abandoned" => count(line).map(Self::Abandoned),
            _ => None,
        }
    }
}

/// A client whose stdout the test does not read until it says so.
struct Stalled {
    client: Client,
    resume_reading: Sender<()>,
    progress: Receiver<Progress>,
    progress_found: Sender<Progress>,
}

fn spawn(working_dir: &Path, stdin: Stdio, stderr: Stdio) -> Child {
    let binary = std::env::var("METEOR_HEADLESS_BIN")
        .unwrap_or_else(|_| env!("CARGO_BIN_EXE_meteor-headless").to_owned());
    let process = Command::new(binary)
        .current_dir(working_dir)
        .stdin(stdin)
        .stdout(Stdio::piped())
        .stderr(stderr)
        .spawn();
    match process {
        Ok(process) => process,
        Err(error) => panic!("the client did not start: {error}"),
    }
}

/// One running client, and everything it said that nobody asked about yet.
struct Client {
    process: Child,
    stdin: Option<ChildStdin>,
    lines: Receiver<Value>,
    events: VecDeque<Value>,
    next_id: u64,
    /// Whether it is a build of protocol version 2, see `PROTOCOL.md`.
    syncs_by_itself: bool,
}

impl Client {
    fn start_in(working_dir: &Path) -> Self {
        let mut process = spawn(working_dir, Stdio::piped(), Stdio::null());
        let stdin = process.stdin.take();
        Self::reading(process, stdin, None)
    }

    /// Lets go of stdout after `ready`, for as long as `resume_reading` asks.
    fn stalled_in(working_dir: &Path, stdin: Stdio) -> Stalled {
        let mut process = spawn(working_dir, stdin, Stdio::piped());
        let Some(stderr) = process.stderr.take() else {
            panic!("the client has no stderr");
        };
        let (progress_found, progress) = channel();
        let found = progress_found.clone();
        std::thread::spawn(move || {
            for line in BufReader::new(stderr).lines().map_while(Result::ok) {
                if let Some(news) = Progress::in_log(&line) {
                    let _ = found.send(news);
                }
            }
        });
        let stdin = process.stdin.take();
        let (resume_reading, resumed) = channel();
        Stalled {
            client: Self::reading(process, stdin, Some(resumed)),
            resume_reading,
            progress,
            progress_found,
        }
    }

    fn reading(mut process: Child, stdin: Option<ChildStdin>, stall: Option<Receiver<()>>) -> Self {
        let Some(stdout) = process.stdout.take() else {
            panic!("the client has no stdout");
        };
        let (line_found, lines) = channel();
        std::thread::spawn(move || {
            let mut stall = stall;
            for line in BufReader::new(stdout).lines().map_while(Result::ok) {
                let value = match serde_json::from_str(&line) {
                    Ok(value) => value,
                    Err(error) => panic!("not a protocol line: {line}: {error}"),
                };
                if line_found.send(value).is_err() {
                    return;
                }
                if let Some(resumed) = stall.take() {
                    let _ = resumed.recv();
                }
            }
        });
        let mut client = Self {
            process,
            stdin,
            lines,
            events: VecDeque::new(),
            next_id: 1,
            syncs_by_itself: false,
        };
        let ready = client.next_line();
        assert_eq!(ready["event"], "ready", "the first line is {ready}");
        assert_eq!(ready["accountId"], Value::Null);
        let version = ready["data"]["protocolVersion"].as_u64();
        let other_build = std::env::var_os("METEOR_HEADLESS_BIN").is_some();
        match version {
            Some(LAST_VERSION_SYNCING_BY_ITSELF) if other_build => {}
            version => assert_eq!(version, Some(PROTOCOL_VERSION)),
        }
        client.syncs_by_itself = version == Some(LAST_VERSION_SYNCING_BY_ITSELF);
        client
    }

    /// Connects the foreground account, which a version 2 build has done.
    fn start_sync(&mut self) {
        if !self.syncs_by_itself {
            self.ok("start_sync", json!({}));
        }
    }

    /// A client configured on `data_dir`, once it told how restoring ended.
    fn on(data_dir: &Path) -> (Self, bool) {
        let mut client = Self::start_in(data_dir);
        let dir = data_dir.to_string_lossy();
        client.ok("configure_storage", json!({ "dataDir": dir }));
        let restored = client.event("session_restored", |_| true)["data"] == json!(true);
        (client, restored)
    }

    fn next_line(&self) -> Value {
        match self.lines.recv() {
            Ok(line) => line,
            Err(_) => panic!("the client ended before the line came"),
        }
    }

    fn write(&mut self, line: &str) {
        let Some(stdin) = self.stdin.as_mut() else {
            panic!("stdin is closed");
        };
        let written = stdin
            .write_all(line.as_bytes())
            .and_then(|()| stdin.write_all(b"\n"));
        if let Err(error) = written {
            panic!("writing a command failed: {error}");
        }
    }

    fn flush(&mut self) {
        if let Some(stdin) = self.stdin.as_mut()
            && let Err(error) = stdin.flush()
        {
            panic!("flushing the commands failed: {error}");
        }
    }

    fn response_to(&mut self, id: Value) -> Value {
        loop {
            let line = self.next_line();
            if line.get("event").is_some() {
                self.events.push_back(line);
            } else if line["id"] == id {
                return line;
            } else {
                panic!("a response nobody waits for: {line}");
            }
        }
    }

    fn send(&mut self, cmd: &str, account: Option<&str>, args: Value) -> Value {
        let id = self.next_id;
        self.next_id += 1;
        let mut line = json!({ "id": id, "cmd": cmd, "args": args });
        if let Some(account) = account {
            line["accountId"] = json!(account);
        }
        self.write(&line.to_string());
        self.response_to(json!(id))
    }

    fn ok(&mut self, cmd: &str, args: Value) -> Value {
        let response = self.send(cmd, None, args);
        match response.get("ok") {
            Some(result) => result.clone(),
            None => panic!("{cmd} failed: {response}"),
        }
    }

    /// The first event called `name` that `matches`, waiting for it if
    /// necessary. What it skips stays for later.
    fn event(&mut self, name: &str, matches: impl Fn(&Value) -> bool) -> Value {
        self.event_that(|event| event["event"] == name && matches(event))
    }

    /// The first event `found` accepts, waiting for it if necessary. What it
    /// skips stays for later.
    fn event_that(&mut self, found: impl Fn(&Value) -> bool) -> Value {
        if let Some(index) = self.events.iter().position(&found)
            && let Some(event) = self.events.remove(index)
        {
            return event;
        }
        loop {
            let line = self.next_line();
            if line.get("event").is_none() {
                panic!("a response nobody waits for: {line}");
            }
            if found(&line) {
                return line;
            }
            self.events.push_back(line);
        }
    }

    /// The rooms of `account`, or of the account in front for `None`.
    fn room_list(&mut self, account: Option<&str>) -> Vec<Value> {
        let response = self.send("room_list", account, json!({}));
        match response["ok"].as_array() {
            Some(rooms) => rooms.clone(),
            None => panic!("room_list failed: {response}"),
        }
    }

    /// The room list of the account in front, once `wanted` accepts it.
    /// Looks again whenever the list changes.
    fn rooms(&mut self, wanted: impl Fn(&[Value]) -> bool) -> Vec<Value> {
        loop {
            let rooms = self.room_list(None);
            if wanted(&rooms) {
                return rooms;
            }
            self.event_of_rooms();
        }
    }

    /// The next event that tells of a change to a room list. A version 2
    /// build sends the rows themselves instead of `room_list_changed`.
    fn event_of_rooms(&mut self) -> Value {
        let names = ["room_list_changed", "room_list", "room_summary"];
        self.event_that(|event| names.iter().any(|name| event["event"] == *name))
    }

    /// The message with `event_id`, once `settled` says it is what the test
    /// waits for. Looks again whenever the timeline changes.
    fn message(&mut self, room: &str, event_id: &str, settled: impl Fn(&Value) -> bool) -> Value {
        loop {
            let snapshot = self.ok("timeline_snapshot", json!({ "timelineKey": room }));
            let items = snapshot["items"].as_array();
            let item = items
                .into_iter()
                .flatten()
                .find(|item| item["eventId"] == event_id && settled(item));
            if let Some(item) = item {
                return item.clone();
            }
            self.event("timeline_changed", |event| {
                event["data"]["timelineKey"] == room
            });
        }
    }

    fn close_stdin(&mut self) {
        self.stdin = None;
    }

    fn exit_status(&mut self) -> ExitStatus {
        match self.process.wait() {
            Ok(status) => status,
            Err(error) => panic!("waiting for the client failed: {error}"),
        }
    }

    fn lines_left(&self) -> Vec<Value> {
        self.lines.iter().collect()
    }

    /// What is left is events a client may hear on its way out, no response.
    fn assert_only_events_left(&self) {
        for line in self.lines_left() {
            assert!(line.get("event").is_some(), "after the end: {line}");
        }
    }

    fn signal(&self, signal: i32) {
        let pid = self.process.id() as i32;
        // SAFETY: only sends a signal, to a child that was not waited for.
        assert_eq!(unsafe { libc::kill(pid, signal) }, 0);
    }
}

impl Drop for Client {
    fn drop(&mut self) {
        let _ = self.process.kill();
        let _ = self.process.wait();
    }
}

fn error_code(response: &Value) -> &Value {
    assert!(response.get("ok").is_none(), "it succeeded: {response}");
    &response["error"]["code"]
}

/// A client signed in on a client of its own.
struct SignedIn {
    client: Client,
    account: String,
    user_id: String,
    dir: ScratchDir,
}

fn sign_in(test: &str, user: usize, device: &str) -> SignedIn {
    let mut signed_in = sign_in_without_sync(test, user, device);
    signed_in.client.start_sync();
    signed_in
}

fn sign_in_without_sync(test: &str, user: usize, device: &str) -> SignedIn {
    let device = &unique(device);
    let dir = scratch_dir(test);
    let (mut client, restored) = Client::on(&dir);
    assert!(!restored);
    let server = homeserver();
    let (username, password) = &server.users[user];
    client.ok(
        "login",
        json!({
            "homeserverUrl": server.url,
            "username": username,
            "password": password,
            "deviceId": device,
        }),
    );
    client.event("login_completed", |event| event["data"]["success"] == true);
    let accounts = client.ok("list_accounts", json!({}));
    let account = &accounts["accounts"][0];
    let Some(id) = account["id"].as_str().map(str::to_owned) else {
        panic!("no account after a login: {accounts}");
    };
    let Some(user_id) = account["userId"].as_str().map(str::to_owned) else {
        panic!("an account without a user: {accounts}");
    };
    SignedIn {
        client,
        account: id,
        user_id,
        dir,
    }
}

/// `name`, not taken yet on a homeserver that outlives this run: a device
/// keeps its keys and a transaction ID its event.
fn unique(name: &str) -> String {
    format!("{name}{}", std::process::id())
}

/// A bare request to the homeserver: what the server thinks, without going
/// through the client under test.
fn http(method: &str, path: &str, token: &str, body: &str) -> Value {
    let server = homeserver();
    let host = server.url.trim_start_matches("http://");
    let mut stream = match TcpStream::connect(host) {
        Ok(stream) => stream,
        Err(error) => panic!("no connection to {host}: {error}"),
    };
    let request = format!(
        "{method} {path} HTTP/1.0\r\nHost: {host}\r\nAuthorization: Bearer {token}\r\n\
         Content-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
        body.len(),
    );
    // HTTP/1.0 keeps the answer unchunked, since this reads it as one JSON text.
    let mut response = String::new();
    let exchanged = stream
        .write_all(request.as_bytes())
        .and_then(|()| stream.read_to_string(&mut response).map(|_| ()));
    if let Err(error) = exchanged {
        panic!("{method} {path} failed: {error}");
    }
    let json = response
        .find('{')
        .zip(response.rfind('}'))
        .map(|(start, end)| &response[start..=end]);
    match json.map(serde_json::from_str) {
        Some(Ok(value)) => value,
        _ => panic!("{method} {path} answered {response}"),
    }
}

fn access_token(client: &mut Client) -> String {
    let result = client.ok("access_token", json!({}));
    match result["accessToken"].as_str() {
        Some(token) if !token.is_empty() => token.to_owned(),
        _ => panic!("no token in {result}"),
    }
}

fn create_room(client: &mut Client, encrypted: bool) -> String {
    let created = client.ok(
        "create_room",
        json!({
            "name": "Protocol test",
            "inviteUserIds": [],
            "joinRule": "invite",
            "publishInDirectory": false,
            "isEncrypted": encrypted,
        }),
    );
    let room = created.as_str().or(created["roomId"].as_str());
    match room {
        Some(room) => room.to_owned(),
        None => panic!("no room in {created}"),
    }
}

fn send_text(client: &mut Client, room: &str, body: &str) -> String {
    let sent = client.ok(
        "send_message",
        json!({ "roomId": room, "body": body, "mentions": [] }),
    );
    match sent["eventId"].as_str() {
        Some(event_id) if event_id.starts_with('$') => event_id.to_owned(),
        _ => panic!("no event ID in {sent}"),
    }
}

fn lists_room(rooms: &[Value], room: &str) -> bool {
    rooms.iter().any(|summary| summary["id"] == json!(room))
}

/// `guest` in `room`, invited by `host`, with the timeline open.
fn join(host: &mut Client, guest: &mut SignedIn, room: &str) {
    host.ok(
        "invite_user_to_room",
        json!({ "roomId": room, "userId": guest.user_id }),
    );
    guest.client.rooms(|rooms| lists_room(rooms, room));
    guest
        .client
        .ok("accept_room_invite", json!({ "roomId": room }));
    guest.client.ok("timeline_open", json!({ "roomId": room }));
}

mod shell {
    use super::*;

    #[test]
    fn nothing_is_created_before_the_client_is_told_where() {
        let dir = scratch_dir("no-files");
        let client = Client::start_in(&dir);
        drop(client);
        let entries = std::fs::read_dir(&*dir).map(Iterator::count);
        assert_eq!(entries.ok(), Some(0));
    }

    #[test]
    fn a_fresh_directory_is_a_client_without_accounts() {
        let dir = scratch_dir("fresh");
        let (mut client, restored) = Client::on(&dir);
        assert!(!restored);
        assert_eq!(client.ok("list_accounts", json!({}))["accounts"], json!([]),);
    }

    #[test]
    fn lines_that_are_no_commands_are_answered_and_the_client_goes_on() {
        let dir = scratch_dir("bad-lines");
        let mut client = Client::start_in(&dir);

        client.write("not json");
        assert_eq!(error_code(&client.response_to(Value::Null)), "invalid");
        client.write(r#"{"cmd":"list_accounts"}"#);
        assert_eq!(error_code(&client.response_to(Value::Null)), "invalid");
        client.write(r#"{"id":77}"#);
        assert_eq!(error_code(&client.response_to(json!(77))), "invalid");
        client.write(r#"{"id":78,"cmd":"list_accounts","args":[]}"#);
        assert_eq!(error_code(&client.response_to(json!(78))), "invalid");
        client.write(r#"{"id":79,"cmd":"send_image","payload":"?"}"#);
        assert_eq!(error_code(&client.response_to(json!(79))), "invalid");

        assert!(
            client
                .send("list_accounts", None, json!({}))
                .get("ok")
                .is_some()
        );
    }

    #[test]
    fn a_command_no_build_has_is_not_ported() {
        let dir = scratch_dir("unknown-command");
        let mut client = Client::start_in(&dir);
        let response = client.send("no_such_command", None, json!({}));
        assert_eq!(error_code(&response), "notPorted");
    }

    #[test]
    fn a_command_for_no_account_says_so() {
        let dir = scratch_dir("no-account");
        let (mut client, _) = Client::on(&dir);
        let key = json!({ "timelineKey": "!r:example.org" });

        let none_running = client.send("timeline_snapshot", None, key.clone());
        assert_eq!(error_code(&none_running), "sessionEnded");
        let unknown = client.send("timeline_snapshot", Some("nobody"), key);
        assert_eq!(error_code(&unknown), "notFound");
    }

    #[test]
    fn a_shutdown_is_answered_last_and_exits_cleanly() {
        let dir = scratch_dir("shutdown");
        let (mut client, _) = Client::on(&dir);
        let response = client.send("shutdown", None, json!({}));
        assert_eq!(response["ok"], Value::Null);
        assert!(response.get("ok").is_some());
        assert_eq!(client.lines_left(), Vec::<Value>::new());
        assert!(client.exit_status().success());
    }

    #[test]
    fn the_end_of_stdin_exits_cleanly_without_a_response() {
        let dir = scratch_dir("end-of-stdin");
        let (mut client, _) = Client::on(&dir);
        client.close_stdin();
        client.assert_only_events_left();
        assert!(client.exit_status().success());
    }

    #[test]
    fn sigterm_exits_like_the_end_of_stdin() {
        let dir = scratch_dir("sigterm");
        let (mut client, _) = Client::on(&dir);
        client.signal(libc::SIGTERM);
        client.assert_only_events_left();
        assert!(client.exit_status().success());
    }

    /// More commands than the process can have read and answered with nobody
    /// reading stdout. Their names, which their responses repeat, are long
    /// enough for that with pipes of a megabyte, as with large memory pages.
    const BURST: u64 = 20_000;

    fn burst_line(id: u64) -> String {
        let name = "no_such_command_".repeat(64);
        format!("{{\"id\":{id},\"cmd\":\"{name}\"}}\n")
    }

    /// Waits until the process is full up, with its stdout left unread. A process
    /// that takes everything it is given gets through the burst instead.
    fn saturated(progress: &Receiver<Progress>) -> u64 {
        match progress.recv() {
            Ok(Progress::Saturated(commands)) => commands,
            other => panic!("not saturated with stdout unread: {other:?}"),
        }
    }

    /// `cat` writes the burst, because a test can end it even while it is stuck in
    /// a write to a full pipe, closing stdin of the client as a dying parent does.
    fn burst_from_a_process(dir: &Path) -> (Child, Stdio) {
        let path = dir.join("commands");
        let lines: String = (1..=BURST).map(burst_line).collect();
        if let Err(error) = std::fs::write(&path, lines) {
            panic!("no file of commands: {error}");
        }
        let writer = Command::new("cat").arg(path).stdout(Stdio::piped()).spawn();
        let mut writer = match writer {
            Ok(writer) => writer,
            Err(error) => panic!("cat did not start: {error}"),
        };
        let Some(stdout) = writer.stdout.take() else {
            panic!("cat has no stdout");
        };
        (writer, Stdio::from(stdout))
    }

    /// The responses of everything up to the end of stdout, once each.
    fn responses_up_to_the_end(client: &Client) -> u64 {
        let mut answered = vec![false; BURST as usize + 1];
        let mut responses = 0;
        for line in client.lines.iter() {
            if line.get("event").is_some() {
                continue;
            }
            let Some(id) = line["id"].as_u64() else {
                panic!("not a response: {line}");
            };
            assert!(!answered[id as usize], "answered twice: {id}");
            answered[id as usize] = true;
            responses += 1;
        }
        responses
    }

    #[test]
    fn a_client_that_stops_reading_stops_new_work_until_it_reads_again() {
        let dir = scratch_dir("stalled-stdout");
        let mut stalled = Client::stalled_in(&dir, Stdio::piped());
        let Some(mut stdin) = stalled.client.stdin.take() else {
            panic!("stdin is closed");
        };
        let all_written = stalled.progress_found.clone();
        let writer = std::thread::spawn(move || {
            for id in 1..=BURST {
                if let Err(error) = stdin.write_all(burst_line(id).as_bytes()) {
                    panic!("writing a command failed: {error}");
                }
            }
            let _ = all_written.send(Progress::AllCommandsWritten);
            // Its end would end the client, which then abandons what still runs.
            stdin
        });

        let started = saturated(&stalled.progress);
        assert!(started < BURST, "it started {started} commands");

        assert!(stalled.resume_reading.send(()).is_ok());
        let mut answered = vec![false; BURST as usize + 1];
        for _ in 1..=BURST {
            let line = loop {
                let line = stalled.client.next_line();
                if line.get("event").is_none() {
                    break line;
                }
            };
            let Some(id) = line["id"].as_u64() else {
                panic!("not a response: {line}");
            };
            assert!(!answered[id as usize], "answered twice: {id}");
            answered[id as usize] = true;
        }
        assert_eq!(
            stalled.progress.recv().ok(),
            Some(Progress::Resumed(started))
        );
        assert!(writer.join().is_ok());
    }

    /// Fills up a client with its stdout unread, has `end` tell it to go, and
    /// checks that it gets on with that before anyone reads its stdout.
    fn ends_though_saturated(test: &str, end: impl FnOnce(&Client, &mut Child)) {
        let dir = scratch_dir(test);
        let (mut writer, stdin) = burst_from_a_process(&dir);
        let mut stalled = Client::stalled_in(&dir, stdin);
        saturated(&stalled.progress);

        end(&stalled.client, &mut writer);

        match stalled.progress.recv() {
            Ok(Progress::Abandoned(commands)) => assert!(commands > 0),
            other => panic!("nothing abandoned with stdout unread: {other:?}"),
        }
        assert!(stalled.resume_reading.send(()).is_ok());
        assert!(responses_up_to_the_end(&stalled.client) < BURST);
        assert!(stalled.client.exit_status().success());
        let _ = writer.kill();
        let _ = writer.wait();
    }

    #[test]
    fn the_end_of_stdin_gets_past_a_saturated_process() {
        ends_though_saturated("hang-up-saturated", |_, writer| {
            assert!(writer.kill().is_ok());
            assert!(writer.wait().is_ok());
        });
    }

    #[test]
    fn sigterm_gets_past_a_saturated_process() {
        ends_though_saturated("sigterm-saturated", |client, _| {
            client.signal(libc::SIGTERM);
        });
    }
}

mod integration {
    use super::*;

    fn is_listed(client: &mut Client, room: &str) -> bool {
        lists_room(&client.room_list(None), room)
    }

    fn invited_room(owner_token: &str, invitee: &str) -> String {
        let body = json!({ "invite": [invitee] }).to_string();
        let created = http("POST", "/_matrix/client/v3/createRoom", owner_token, &body);
        match created["room_id"].as_str() {
            Some(room) => room.to_owned(),
            None => panic!("no room: {created}"),
        }
    }

    fn up_to_date(client: &mut Client) {
        client.event("sync_state", |event| event["data"]["state"] == "idle");
    }

    #[test]
    #[ignore = "needs a build that signs in, see \"Testing\" in PROTOCOL.md"]
    fn a_device_exists_after_its_login_and_hears_only_while_it_syncs() {
        let mut alice = sign_in("sync-on-request-a", 0, "ALWAYSONDEVICE");
        let mut bob = sign_in_without_sync("sync-on-request-b", 1, "ONREQUESTDEVICE");
        if bob.client.syncs_by_itself {
            return;
        }
        let alice_token = access_token(&mut alice.client);
        let query = json!({ "device_keys": { &bob.user_id: [] } }).to_string();
        let keys = http(
            "POST",
            "/_matrix/client/v3/keys/query",
            &alice_token,
            &query,
        );
        assert!(
            keys["device_keys"][&bob.user_id][unique("ONREQUESTDEVICE")].is_object(),
            "the device is not there to send keys to: {keys}"
        );

        let first = invited_room(&alice_token, &bob.user_id);
        assert!(!is_listed(&mut bob.client, &first));
        bob.client.ok("start_sync", json!({}));
        up_to_date(&mut bob.client);
        assert!(is_listed(&mut bob.client, &first));

        bob.client.ok("stop_sync", json!({}));
        let second = invited_room(&alice_token, &bob.user_id);
        assert!(!is_listed(&mut bob.client, &second));
        bob.client.ok("start_sync", json!({}));
        up_to_date(&mut bob.client);
        assert!(is_listed(&mut bob.client, &second));
    }

    #[test]
    #[ignore = "needs a build that signs in, see \"Testing\" in PROTOCOL.md"]
    fn a_login_reaches_the_server_as_the_device_it_names_and_shows_the_token() {
        let mut alice = sign_in("device-id", 0, "PROTOCOLDEVICE");
        let token = access_token(&mut alice.client);
        let whoami = http("GET", "/_matrix/client/v3/account/whoami", &token, "");
        assert_eq!(whoami["device_id"], json!(unique("PROTOCOLDEVICE")));
        assert_eq!(whoami["user_id"], json!(alice.user_id));
    }

    #[test]
    #[ignore = "needs a build that signs in, see \"Testing\" in PROTOCOL.md"]
    fn events_of_an_account_name_it_and_events_of_the_app_do_not() {
        let mut alice = sign_in("event-scope", 0, "SCOPEDEVICE");
        let sync = alice.client.event("sync_state", |_| true);
        assert_eq!(sync["accountId"], json!(alice.account));
        assert!(sync["data"]["state"].is_string());
        let timeline_for_other_account = alice.client.send(
            "timeline_snapshot",
            Some("nobody"),
            json!({ "timelineKey": "!r:s" }),
        );
        assert_eq!(error_code(&timeline_for_other_account), "notFound");
    }

    /// A second account of `first`'s client, in front and connected.
    fn add_account(first: &mut SignedIn, user: usize, device: &str) -> String {
        let server = homeserver();
        let (username, password) = &server.users[user];
        first.client.ok(
            "login",
            json!({
                "homeserverUrl": server.url,
                "username": username,
                "password": password,
                "deviceId": unique(device),
            }),
        );
        first
            .client
            .event("login_completed", |event| event["data"]["success"] == true);
        let accounts = first.client.ok("list_accounts", json!({}));
        let accounts = accounts["accounts"].as_array().cloned().unwrap_or_default();
        let added = accounts.iter().find(|account| account["isActive"] == true);
        let Some(id) = added.and_then(|account| account["id"].as_str()) else {
            panic!("the login is not in front: {accounts:?}");
        };
        let id = id.to_owned();
        let started = first.client.send("start_sync", Some(&id), json!({}));
        assert!(started.get("ok").is_some(), "{started}");
        id
    }

    fn room_of(client: &mut Client, account: &str) -> String {
        let args = json!({
            "name": "Two accounts",
            "inviteUserIds": [],
            "joinRule": "invite",
            "publishInDirectory": false,
            "isEncrypted": false,
        });
        let created = client.send("create_room", Some(account), args);
        let created = &created["ok"];
        match created.as_str().or(created["roomId"].as_str()) {
            Some(room) => room.to_owned(),
            None => panic!("no room in {created}"),
        }
    }

    /// Waits for `account` to hear of `room`, and fails if any other does.
    fn hears_of_room(client: &mut Client, account: &str, room: &str) {
        loop {
            let changed = client.event_of_rooms();
            let Some(heard) = changed["accountId"].as_str() else {
                panic!("a room list of no account: {changed}");
            };
            // An event can still be waiting from an account that ended since,
            // and an ended account lists no room.
            let response = client.send("room_list", Some(heard), json!({}));
            if response["error"]["code"] == "sessionEnded" {
                continue;
            }
            let Some(rooms) = response["ok"].as_array() else {
                panic!("room_list failed: {response}");
            };
            if lists_room(rooms, room) {
                assert_eq!(heard, account);
                return;
            }
        }
    }

    #[test]
    #[ignore = "needs a build that signs in, see \"Testing\" in PROTOCOL.md"]
    fn two_accounts_of_a_client_stay_online_apart_and_one_ending_leaves_the_other() {
        let mut first = sign_in("two-accounts", 0, "FIRSTOFTWO");
        let first_id = first.account.clone();
        let first_token = access_token(&mut first.client);
        let second_id = add_account(&mut first, 1, "SECONDOFTWO");
        let client = &mut first.client;

        let room = room_of(client, &first_id);
        hears_of_room(client, &first_id, &room);
        let room = room_of(client, &second_id);
        hears_of_room(client, &second_id, &room);

        client.ok("switch_account", json!({ "accountId": first_id }));
        let room = room_of(client, &second_id);
        hears_of_room(client, &second_id, &room);

        client.ok("switch_account", json!({ "accountId": second_id }));
        http("POST", "/_matrix/client/v3/logout", &first_token, "{}");
        client.event("accounts_changed", |_| true);
        let accounts = client.ok("list_accounts", json!({}));
        let accounts = accounts["accounts"].as_array().cloned().unwrap_or_default();
        let ended = accounts
            .iter()
            .find(|account| account["id"] == json!(first_id));
        assert_eq!(
            ended.map(|account| &account["needsSignIn"]),
            Some(&json!(true))
        );
        let room = room_of(client, &second_id);
        hears_of_room(client, &second_id, &room);
    }

    #[test]
    #[ignore = "needs a build that signs in, see \"Testing\" in PROTOCOL.md"]
    fn a_turned_down_password_has_its_code() {
        let server = homeserver();
        let dir = scratch_dir("bad-password");
        let (mut client, _) = Client::on(&dir);
        let response = client.send(
            "login",
            None,
            json!({
                "homeserverUrl": server.url,
                "username": server.users[0].0,
                "password": "not the password",
            }),
        );
        assert_eq!(error_code(&response), "incorrectPassword");
    }

    fn state_of(token: &str, room: &str, event_type: &str, state_key: &str) -> Value {
        let path = format!("/_matrix/client/v3/rooms/{room}/state/{event_type}/{state_key}");
        http("GET", &path, token, "")
    }

    fn room_id_in(created: &Value) -> String {
        let room = created.as_str().or(created["roomId"].as_str());
        match room {
            Some(room) => room.to_owned(),
            None => panic!("no room in {created}"),
        }
    }

    #[test]
    #[ignore = "needs a build that signs in, see \"Testing\" in PROTOCOL.md"]
    fn a_created_room_is_on_the_server_as_described_and_listed_at_once() {
        let mut alice = sign_in("create-a", 0, "CREATOR");
        let bob = sign_in("create-b", 1, "INVITEE");
        let alias = unique("created-room");

        let created = alice.client.ok(
            "create_room",
            json!({
                "name": " Described ",
                "topic": "On the server",
                "roomAliasName": alias,
                "inviteUserIds": [bob.user_id],
                "joinRule": "invite",
                "publishInDirectory": false,
                "isEncrypted": true,
            }),
        );
        let room = room_id_in(&created);

        assert_eq!(created["addedToSpace"], true);
        assert!(is_listed(&mut alice.client, &room));
        let token = access_token(&mut alice.client);
        let name = state_of(&token, &room, "m.room.name", "");
        assert_eq!(name["name"], "Described");
        let topic = state_of(&token, &room, "m.room.topic", "");
        assert_eq!(topic["topic"], "On the server");
        let encryption = state_of(&token, &room, "m.room.encryption", "");
        assert_eq!(encryption["algorithm"], "m.megolm.v1.aes-sha2");
        let join_rules = state_of(&token, &room, "m.room.join_rules", "");
        assert_eq!(join_rules["join_rule"], "invite");
        let invitee = state_of(&token, &room, "m.room.member", &bob.user_id);
        assert_eq!(invitee["membership"], "invite");
    }

    #[test]
    #[ignore = "needs a build that signs in, see \"Testing\" in PROTOCOL.md"]
    fn the_invitee_of_a_created_room_hears_of_it() {
        let mut alice = sign_in("invited-a", 0, "INVITER");
        let mut bob = sign_in("invited-b", 1, "INVITED");

        let created = alice.client.ok(
            "create_room",
            json!({
                "name": "Come in",
                "inviteUserIds": [bob.user_id],
                "joinRule": "invite",
                "publishInDirectory": false,
                "isEncrypted": false,
            }),
        );
        let room = room_id_in(&created);

        bob.client.rooms(|rooms| lists_room(rooms, &room));
    }

    #[test]
    #[ignore = "needs a build that signs in, see \"Testing\" in PROTOCOL.md"]
    fn an_invited_user_joins_and_leaves_as_the_server_sees_it() {
        let mut alice = sign_in("joining-a", 0, "HOST");
        let mut bob = sign_in("joining-b", 1, "GUEST");
        let created = alice.client.ok(
            "create_room",
            json!({
                "name": "Come and go",
                "inviteUserIds": [bob.user_id],
                "joinRule": "invite",
                "publishInDirectory": false,
                "isEncrypted": false,
            }),
        );
        let room = room_id_in(&created);
        let token = access_token(&mut alice.client);
        bob.client.rooms(|rooms| lists_room(rooms, &room));

        bob.client
            .ok("accept_room_invite", json!({ "roomId": room }));

        let joined = state_of(&token, &room, "m.room.member", &bob.user_id);
        assert_eq!(joined["membership"], "join");

        bob.client.ok("leave_room", json!({ "roomId": room }));

        let left = state_of(&token, &room, "m.room.member", &bob.user_id);
        assert_eq!(left["membership"], "leave");
        assert!(!is_listed(&mut bob.client, &room));
    }

    #[test]
    #[ignore = "needs a build that signs in, see \"Testing\" in PROTOCOL.md"]
    fn sync_takes_a_created_room_over_from_the_row_the_command_left() {
        let mut alice = sign_in("create-sync", 0, "SYNCCREATOR");

        let room = create_room(&mut alice.client, true);

        alice.client.rooms(|rooms| {
            rooms.iter().any(|summary| {
                summary["id"] == json!(room)
                    && summary["isEncrypted"] == true
                    && summary["name"] == "Protocol test"
                    && summary["lastMessage"].is_object()
            })
        });
    }

    /// Not starting sync is what keeps the message ahead of the room's state.
    #[test]
    #[ignore = "needs a build that signs in, see \"Testing\" in PROTOCOL.md"]
    fn a_message_ahead_of_the_first_sync_of_a_created_room_is_encrypted() {
        let mut alice = sign_in_without_sync("send-early-a", 0, "EARLYA");
        let bob = sign_in("send-early-b", 1, "EARLYB");
        let created = alice.client.ok(
            "create_room",
            json!({
                "name": "Early",
                "inviteUserIds": [bob.user_id],
                "joinRule": "invite",
                "publishInDirectory": false,
                "isEncrypted": true,
            }),
        );
        let room = room_id_in(&created);

        let event_id = send_text(&mut alice.client, &room, "ahead of sync");

        let token = access_token(&mut alice.client);
        let path = format!("/_matrix/client/v3/rooms/{room}/event/{event_id}");
        let event = http("GET", &path, &token, "");
        assert_eq!(event["type"], "m.room.encrypted", "{event}");
        assert!(!event.to_string().contains("ahead of sync"), "{event}");
    }

    #[test]
    #[ignore = "needs a build that signs in, see \"Testing\" in PROTOCOL.md"]
    fn a_taken_alias_has_its_own_error() {
        let mut alice = sign_in("alias-taken", 0, "ALIASOWNER");
        let args = json!({
            "name": "Taken",
            "roomAliasName": unique("taken-alias"),
            "inviteUserIds": [],
            "joinRule": "public",
            "publishInDirectory": false,
            "isEncrypted": false,
        });
        alice.client.ok("create_room", args.clone());

        let second = alice.client.send("create_room", None, args);

        assert_eq!(error_code(&second), "addressInUse");
    }

    #[test]
    #[ignore = "needs a build that signs in, see \"Testing\" in PROTOCOL.md"]
    fn a_direct_chat_is_marked_on_the_server_and_found_again() {
        let mut alice = sign_in_without_sync("direct-a", 0, "DIRECTA");
        let bob = sign_in("direct-b", 1, "DIRECTB");
        let token = access_token(&mut alice.client);
        let path = format!(
            "/_matrix/client/v3/user/{}/account_data/m.direct",
            alice.user_id
        );
        // Accounts of a reused server may have a chat already, which would be
        // found instead of a new one.
        http("PUT", &path, &token, "{}");
        alice.client.start_sync();

        let args = json!({ "userId": bob.user_id });
        let created = alice.client.ok("create_direct_chat", args.clone());
        let room = room_id_in(&created);

        let encryption = state_of(&token, &room, "m.room.encryption", "");
        assert_eq!(encryption["algorithm"], "m.megolm.v1.aes-sha2");
        let invitee = state_of(&token, &room, "m.room.member", &bob.user_id);
        assert_eq!(invitee["membership"], "invite");
        assert_eq!(invitee["is_direct"], true);
        let direct = http("GET", &path, &token, "");
        assert_eq!(direct[&bob.user_id], json!([room]));

        let again = alice.client.ok("create_direct_chat", args);
        assert_eq!(room_id_in(&again), room);
    }

    #[test]
    #[ignore = "needs a build that signs in, see \"Testing\" in PROTOCOL.md"]
    fn a_room_of_a_space_is_linked_from_it() {
        let mut alice = sign_in("space-a", 0, "SPACEOWNER");
        let token = access_token(&mut alice.client);
        let body = json!({ "creation_content": { "type": "m.space" } }).to_string();
        let space = http("POST", "/_matrix/client/v3/createRoom", &token, &body);
        let Some(space) = space["room_id"].as_str() else {
            panic!("no space: {space}");
        };
        alice.client.rooms(|rooms| lists_room(rooms, space));

        let created = alice.client.ok(
            "create_room",
            json!({
                "name": "Child",
                "inviteUserIds": [],
                "joinRule": "invite",
                "publishInDirectory": false,
                "isEncrypted": false,
                "parentSpaceId": space,
            }),
        );
        let room = room_id_in(&created);

        assert_eq!(created["addedToSpace"], true);
        let parent = state_of(&token, &room, "m.space.parent", space);
        assert_eq!(parent["canonical"], true);
        let child = state_of(&token, space, "m.space.child", &room);
        assert!(child["via"].is_array(), "{child}");
    }

    #[test]
    #[ignore = "needs a build that signs in, see \"Testing\" in PROTOCOL.md"]
    fn a_message_reaches_the_other_client_under_the_id_the_sender_got() {
        let mut alice = sign_in("send-a", 0, "SENDERDEVICE");
        let mut bob = sign_in("send-b", 1, "RECEIVERDEVICE");
        let room = create_room(&mut alice.client, true);
        join(&mut alice.client, &mut bob, &room);

        let event_id = send_text(&mut alice.client, &room, "hello over the protocol");

        let message = bob.client.message(&room, &event_id, |item| {
            item["content"]["kind"] != "unableToDecrypt"
        });
        assert_eq!(message["body"], "hello over the protocol");
        assert_eq!(message["senderId"], json!(alice.user_id));
        assert!(message.get("decryption").is_none());
        assert_eq!(
            message["shield"],
            json!({ "colour": "red", "code": "unsignedDevice" }),
        );
    }

    #[test]
    #[ignore = "needs a build that signs in, see \"Testing\" in PROTOCOL.md"]
    fn a_plain_message_in_an_encrypted_room_has_a_red_shield() {
        let mut alice = sign_in("shield-a", 0, "PLAINDEVICE");
        let mut bob = sign_in("shield-b", 1, "SHIELDDEVICE");
        let room = create_room(&mut alice.client, true);
        join(&mut alice.client, &mut bob, &room);

        let token = access_token(&mut alice.client);
        let sent = http(
            "PUT",
            &format!(
                "/_matrix/client/v3/rooms/{room}/send/m.room.message/{}",
                unique("plain")
            ),
            &token,
            r#"{"msgtype":"m.text","body":"in the clear"}"#,
        );
        let Some(event_id) = sent["event_id"].as_str() else {
            panic!("the server sent nothing: {sent}");
        };

        let message = bob.client.message(&room, event_id, |_| true);
        assert_eq!(
            message["shield"],
            json!({ "colour": "red", "code": "sentInClear" }),
        );
    }

    #[test]
    #[ignore = "needs a build that signs in, see \"Testing\" in PROTOCOL.md"]
    fn a_message_without_its_key_ends_up_failed_and_not_decrypting() {
        let mut alice = sign_in("utd-a", 0, "NOKEYSENDER");
        let mut bob = sign_in("utd-b", 1, "NOKEYRECEIVER");
        let room = create_room(&mut alice.client, true);
        join(&mut alice.client, &mut bob, &room);

        let token = access_token(&mut alice.client);
        let sent = http(
            "PUT",
            &format!(
                "/_matrix/client/v3/rooms/{room}/send/m.room.encrypted/{}",
                unique("nokey")
            ),
            &token,
            &json!({
                "algorithm": "m.megolm.v1.aes-sha2",
                "ciphertext": "AwgAEhBnobodyhasthekey",
                "device_id": "NOKEYSENDER",
                "sender_key": "aGVsbG8gd29ybGQgaGVsbG8gd29ybGQgaGVsbG8gd28",
                "session_id": "aGVsbG8gd29ybGQgaGVsbG8gd29ybGQgaGVsbG8gd28",
            })
            .to_string(),
        );
        let Some(event_id) = sent["event_id"].as_str() else {
            panic!("the server sent nothing: {sent}");
        };

        bob.client.message(&room, event_id, |_| true);
        bob.client
            .ok("retry_room_decryption", json!({ "roomId": &room }));
        loop {
            let message = bob.client.message(&room, event_id, |_| true);
            assert_eq!(message["content"]["kind"], "unableToDecrypt");
            if message["decryption"] == "failed" {
                return;
            }
            assert_eq!(message["decryption"], "decrypting");
            bob.client.event("room_key_download", |event| {
                event["data"]["roomId"] == json!(room)
            });
        }
    }

    #[test]
    #[ignore = "needs a build that signs in, see \"Testing\" in PROTOCOL.md"]
    fn a_second_process_resolves_a_push_next_to_the_running_client() {
        let mut alice = sign_in("push-a", 0, "PUSHSENDER");
        let mut bob = sign_in("push-b", 1, "PUSHRECEIVER");
        let room = create_room(&mut alice.client, true);
        join(&mut alice.client, &mut bob, &room);
        let event_id = send_text(&mut alice.client, &room, "seen from the extension");
        bob.client.message(&room, &event_id, |item| {
            item["content"]["kind"] != "unableToDecrypt"
        });

        let working_dir = scratch_dir("push-process");
        let mut extension = Client::start_in(&working_dir);
        let notification = extension.ok(
            "fetch_notification",
            json!({
                "dataDir": bob.dir.to_string_lossy(),
                "accountId": bob.account,
                "roomId": room,
                "eventId": event_id,
            }),
        );
        assert_eq!(notification["eventId"], json!(event_id), "{notification}");
        assert_eq!(
            notification["preview"]["body"], "seen from the extension",
            "{notification}",
        );
    }

    #[test]
    #[ignore = "needs a build that signs in, see \"Testing\" in PROTOCOL.md"]
    fn a_killed_client_comes_back_with_its_account() {
        let mut alice = sign_in("kill", 0, "KILLEDDEVICE");
        alice.client.signal(libc::SIGKILL);
        assert!(!alice.client.exit_status().success());

        let (mut restarted, restored) = Client::on(&alice.dir);
        assert!(restored);
        restarted.start_sync();
        let accounts = restarted.ok("list_accounts", json!({}));
        assert_eq!(accounts["accounts"][0]["id"], json!(alice.account));
        let room = create_room(&mut restarted, false);
        send_text(&mut restarted, &room, "back again");
    }

    #[test]
    #[ignore = "needs a build that signs in, see \"Testing\" in PROTOCOL.md"]
    fn account_lock_keeps_a_second_process_out() {
        let mut alice = sign_in("two-processes", 0, "LOCKDEVICE");
        let (mut second, restored) = Client::on(&alice.dir);
        assert!(!restored);
        let args = json!({ "accountId": alice.account });
        let taken = second.send("switch_account", None, args.clone());
        assert_eq!(error_code(&taken), "accountInUse");

        alice.client.ok("shutdown", json!({}));
        assert!(alice.client.exit_status().success());
        second.ok("switch_account", args);
    }
    #[test]
    #[ignore = "needs a build that signs in, see \"Testing\" in PROTOCOL.md"]
    fn notification_commands_need_no_storage() {
        let dir = scratch_dir("notifications");
        let mut client = Client::start_in(&dir);
        let data_dir = dir.to_string_lossy();
        let fetched = client.send(
            "fetch_notification",
            None,
            json!({ "dataDir": data_dir, "roomId": "!r:s", "eventId": "$e" }),
        );
        let acted = client.send(
            "notification_action",
            None,
            json!({ "dataDir": data_dir, "roomId": "!r:s" }),
        );
        assert_eq!(fetched["ok"]["status"], "failed", "{fetched}");
        assert_eq!(acted["ok"], json!({ "replySent": false }));
    }

    /// Takes connections, tells when a request came in, and answers nothing for
    /// as long as the test runs.
    fn silent_server() -> (String, Receiver<()>) {
        let listener = match TcpListener::bind("127.0.0.1:0") {
            Ok(listener) => listener,
            Err(error) => panic!("no port for the server: {error}"),
        };
        let url = match listener.local_addr() {
            Ok(address) => format!("http://{address}"),
            Err(error) => panic!("the server has no address: {error}"),
        };
        let (request_came, requests) = channel();
        std::thread::spawn(move || {
            let mut held = Vec::new();
            for mut stream in listener.incoming().map_while(Result::ok) {
                let mut start = [0; 1];
                if stream.read_exact(&mut start).is_ok() {
                    let _ = request_came.send(());
                }
                held.push(stream);
            }
        });
        (url, requests)
    }

    fn login_line(id: u64, homeserver: &str) -> String {
        json!({
            "id": id,
            "cmd": "login",
            "args": { "homeserverUrl": homeserver, "username": "nobody", "password": "nothing" },
        })
        .to_string()
    }

    #[test]
    #[ignore = "needs a build that signs in, see \"Testing\" in PROTOCOL.md"]
    fn sigterm_ends_a_login_the_server_never_answers() {
        let (server, requests) = silent_server();
        let dir = scratch_dir("hung-login-sigterm");
        let (mut client, _) = Client::on(&dir);
        client.write(&login_line(100, &server));
        client.flush();
        assert!(requests.recv().is_ok());

        client.signal(libc::SIGTERM);

        client.assert_only_events_left();
        assert!(client.exit_status().success());
    }

    #[test]
    #[ignore = "needs a build that signs in, see \"Testing\" in PROTOCOL.md"]
    fn the_end_of_stdin_ends_logins_that_took_every_slot() {
        let (server, requests) = silent_server();
        let dir = scratch_dir("hung-logins-hang-up");
        let (mut client, _) = Client::on(&dir);
        for id in 100..=164 {
            client.write(&login_line(id, &server));
        }
        client.flush();
        assert!(requests.recv().is_ok());

        client.close_stdin();

        client.assert_only_events_left();
        assert!(client.exit_status().success());
    }
}
