//! Verification, key backup and recovery between real clients, one process
//! per device, against a real homeserver:
//!
//! ```text
//! METEOR_HEADLESS_HOMESERVER=http://127.0.0.1:PORT \
//! METEOR_HEADLESS_REGISTRATION_TOKEN=meteor-dev \
//!     cargo nextest run -p headless --run-ignored only -E 'test(/live_tests::/)'
//! ```
//!
//! Synapse is the server to use. Continuwuity's sliding sync passes over a
//! to-device message now and then when it is sent during a sync, and a test
//! then waits for a step of the flow that never comes.
//!
//! Each test registers users of its own, since a backup or an identity belongs
//! to the whole account.

#[allow(dead_code, reason = "the tests take only directories from it")]
#[path = "../../hub/src/client/testing/scratch.rs"]
mod scratch;

mod live_tests {
    use super::scratch::{ScratchDir, scratch_dir};
    use serde_json::{Value, json};
    use std::{
        collections::VecDeque,
        io::{BufRead, BufReader, Read, Write},
        net::TcpStream,
        path::Path,
        process::{Child, ChildStdin, Command, Stdio},
        sync::mpsc::{Receiver, channel},
        time::{SystemTime, UNIX_EPOCH},
    };

    const PASSWORD: &str = "meteor-security-pass";

    fn required_env(name: &str) -> String {
        match std::env::var(name) {
            Ok(value) if !value.is_empty() => value,
            _ => panic!("the live tests need {name}"),
        }
    }

    fn homeserver() -> String {
        required_env("METEOR_HEADLESS_HOMESERVER")
    }

    fn http(method: &str, path: &str, token: &str, body: &Value) -> Value {
        let url = homeserver();
        let host = url.trim_start_matches("http://");
        let mut stream = match TcpStream::connect(host) {
            Ok(stream) => stream,
            Err(error) => panic!("no connection to {host}: {error}"),
        };
        let body = body.to_string();
        let authorization = match token {
            "" => String::new(),
            token => format!("Authorization: Bearer {token}\r\n"),
        };
        let request = format!(
            "{method} {path} HTTP/1.0\r\nHost: {host}\r\n{authorization}\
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

    /// Registers a user no earlier run has, with `name` to tell them apart.
    fn registered(name: &str) -> String {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|elapsed| elapsed.as_nanos())
            .unwrap_or_default();
        let username = format!("{name}-{}-{nanos}", std::process::id());
        let path = "/_matrix/client/v3/register";
        let request = json!({ "username": username, "password": PASSWORD, "inhibit_login": true });
        let challenge = http("POST", path, "", &request);
        let auth = json!({
            "type": "m.login.registration_token",
            "token": required_env("METEOR_HEADLESS_REGISTRATION_TOKEN"),
            "session": challenge["session"],
        });
        let mut request = request;
        request["auth"] = auth;
        let mut done = http("POST", path, "", &request);
        if done["user_id"].is_null() {
            // Synapse has a second stage after the token.
            request["auth"] = json!({ "type": "m.login.dummy", "session": challenge["session"] });
            done = http("POST", path, "", &request);
        }
        assert!(done["user_id"].is_string(), "not registered: {done}");
        username
    }

    /// One device: a process with a data directory of its own.
    struct Device {
        process: Child,
        stdin: ChildStdin,
        lines: Receiver<Value>,
        events: VecDeque<Value>,
        next_id: u64,
        user_id: String,
        device_id: String,
        _dir: ScratchDir,
    }

    impl Drop for Device {
        fn drop(&mut self) {
            let _ = self.process.kill();
            let _ = self.process.wait();
        }
    }

    fn started(dir: &Path) -> (Child, ChildStdin, Receiver<Value>) {
        let binary = std::env::var("METEOR_HEADLESS_BIN")
            .unwrap_or_else(|_| env!("CARGO_BIN_EXE_meteor-headless").to_owned());
        let process = Command::new(binary)
            .current_dir(dir)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn();
        let mut process = match process {
            Ok(process) => process,
            Err(error) => panic!("the client did not start: {error}"),
        };
        let (Some(stdin), Some(stdout)) = (process.stdin.take(), process.stdout.take()) else {
            panic!("the client has no pipes");
        };
        let (found, lines) = channel();
        std::thread::spawn(move || {
            for line in BufReader::new(stdout).lines().map_while(Result::ok) {
                let Ok(value) = serde_json::from_str::<Value>(&line) else {
                    panic!("not a protocol line: {line}");
                };
                if found.send(value).is_err() {
                    return;
                }
            }
        });
        (process, stdin, lines)
    }

    impl Device {
        /// Signs `user` in on a new device named `device`, connected.
        fn new(test: &str, user: &str, device: &str) -> Self {
            let mut this = Self::signed_in(test, user, device);
            this.ok("start_sync", json!({}));
            this
        }

        fn signed_in(test: &str, user: &str, device: &str) -> Self {
            let dir = scratch_dir(test);
            let (process, stdin, lines) = started(&dir);
            let mut this = Self {
                process,
                stdin,
                lines,
                events: VecDeque::new(),
                next_id: 1,
                user_id: String::new(),
                device_id: device.to_owned(),
                _dir: dir,
            };
            this.event("ready", |_| true);
            let data_dir = this._dir.to_string_lossy().into_owned();
            this.ok("configure_storage", json!({ "dataDir": data_dir }));
            this.event("session_restored", |_| true);
            this.ok(
                "login",
                json!({
                    "homeserverUrl": homeserver(),
                    "username": user,
                    "password": PASSWORD,
                    "deviceId": device,
                }),
            );
            this.event("login_completed", |event| event["data"]["success"] == true);
            let accounts = this.ok("list_accounts", json!({}));
            let Some(user_id) = accounts["accounts"][0]["userId"].as_str() else {
                panic!("no account after a login: {accounts}");
            };
            this.user_id = user_id.to_owned();
            this
        }

        fn next_line(&self) -> Value {
            match self.lines.recv() {
                Ok(line) => line,
                Err(_) => panic!("{} ended", self.device_id),
            }
        }

        fn send(&mut self, cmd: &str, args: Value) -> Value {
            let id = self.next_id;
            self.next_id += 1;
            let line = json!({ "id": id, "cmd": cmd, "args": args }).to_string();
            let written = writeln!(self.stdin, "{line}").and_then(|()| self.stdin.flush());
            if let Err(error) = written {
                panic!("writing {cmd} failed: {error}");
            }
            loop {
                let line = self.next_line();
                if line.get("event").is_some() {
                    self.events.push_back(line);
                } else if line["id"] == json!(id) {
                    return line;
                } else {
                    panic!("a response nobody waits for: {line}");
                }
            }
        }

        fn ok(&mut self, cmd: &str, args: Value) -> Value {
            let response = self.send(cmd, args);
            match response.get("ok") {
                Some(result) => result.clone(),
                None => panic!("{cmd} failed: {response}"),
            }
        }

        fn event(&mut self, name: &str, matches: impl Fn(&Value) -> bool) -> Value {
            let found = |event: &Value| event["event"] == name && matches(event);
            if let Some(index) = self.events.iter().position(found)
                && let Some(event) = self.events.remove(index)
            {
                return event;
            }
            loop {
                let line = self.next_line();
                if found(&line) {
                    return line;
                }
                self.events.push_back(line);
            }
        }

        /// The first status `wanted` accepts, asking once and then following
        /// the events.
        fn status(&mut self, wanted: impl Fn(&Value) -> bool) -> Value {
            let now = self.ok("verification_status", json!({}));
            if wanted(&now) {
                return now;
            }
            loop {
                let event = self.next_status_event();
                if wanted(&event) {
                    return event;
                }
            }
        }

        fn next_status_event(&mut self) -> Value {
            self.event("verification_status", |_| true)["data"].clone()
        }

        fn knows_device(&mut self, device: &str) {
            self.status(|status| {
                status["devices"]
                    .as_array()
                    .is_some_and(|devices| devices.iter().any(|known| known["deviceId"] == device))
            });
        }

        fn flow(&mut self, wanted: impl Fn(&Value) -> bool) -> Value {
            let status = self.status(|status| flow_of(status, &wanted).is_some());
            match flow_of(&status, &wanted) {
                Some(flow) => flow,
                None => panic!("the flow is gone from {status}"),
            }
        }

        fn flow_args(flow: &Value) -> Value {
            json!({ "userId": flow["userId"], "flowId": flow["flowId"] })
        }

        fn flow_in(&mut self, flow_id: &Value, state: &str) -> Value {
            self.flow(|flow| flow["flowId"] == *flow_id && flow["state"] == state)
        }
    }

    fn flow_of(status: &Value, wanted: &impl Fn(&Value) -> bool) -> Option<Value> {
        status["flows"]
            .as_array()?
            .iter()
            .find(|flow| wanted(flow))
            .cloned()
    }

    /// The requester starts by itself once the request is accepted.
    fn compare(requester: &mut Device, peer: &mut Device, flow_id: &Value) {
        let theirs = peer.flow_in(flow_id, "readyToCompare");
        let ours = requester.flow_in(flow_id, "readyToCompare");
        assert_eq!(ours["emojis"], theirs["emojis"]);
        assert_eq!(ours["emojis"].as_array().map(Vec::len), Some(7));
    }

    fn confirm(device: &mut Device, flow_id: &Value) {
        let flow = device.flow_in(flow_id, "readyToCompare");
        device.ok("confirm_sas_verification", Device::flow_args(&flow));
    }

    fn verify_devices(requester: &mut Device, peer: &mut Device) {
        requester.knows_device(&peer.device_id.clone());
        let flow_id = requester.ok(
            "start_sas_verification",
            json!({ "deviceId": peer.device_id }),
        );
        let flow = peer.flow_in(&flow_id, "requested");
        peer.ok("accept_sas_verification", Device::flow_args(&flow));
        compare(requester, peer, &flow_id);
        confirm(requester, &flow_id);
        confirm(peer, &flow_id);
        requester.flow_in(&flow_id, "done");
        peer.flow_in(&flow_id, "done");
    }

    fn request_between(requester: &mut Device, peer: &mut Device) -> Value {
        requester.knows_device(&peer.device_id.clone());
        let flow_id = requester.ok(
            "start_sas_verification",
            json!({ "deviceId": peer.device_id }),
        );
        peer.flow_in(&flow_id, "requested");
        flow_id
    }

    fn token(device: &mut Device) -> String {
        let result = device.ok("access_token", json!({}));
        match result["accessToken"].as_str() {
            Some(token) => token.to_owned(),
            None => panic!("no token in {result}"),
        }
    }

    fn master_key(device: &mut Device) -> Value {
        let token = token(device);
        let query = json!({ "device_keys": { &device.user_id: [] } });
        let keys = http("POST", "/_matrix/client/v3/keys/query", &token, &query);
        keys["master_keys"][&device.user_id]["keys"].clone()
    }

    fn backup_version(device: &mut Device) -> Value {
        let token = token(device);
        http(
            "GET",
            "/_matrix/client/v3/room_keys/version",
            &token,
            &json!({}),
        )
    }

    fn join(device: &mut Device, room: &str) {
        let token = token(device);
        let path = format!("/_matrix/client/v3/join/{room}");
        let joined = http("POST", &path, &token, &json!({}));
        assert!(joined["room_id"].is_string(), "not joined: {joined}");
    }

    /// A direct chat with both in it.
    fn direct_chat(host: &mut Device, guest: &mut Device) -> String {
        let user_id = guest.user_id.clone();
        let created = host.ok("create_direct_chat", json!({ "userId": user_id }));
        let Some(room) = created.as_str() else {
            panic!("no room in {created}");
        };
        join(guest, room);
        room.to_owned()
    }

    #[test]
    #[ignore = "needs a homeserver"]
    fn two_devices_verify_each_other() {
        let user = registered("sas");
        let mut first = Device::new("sas-first", &user, "FIRST");
        let mut second = Device::new("sas-second", &user, "SECOND");
        verify_devices(&mut first, &mut second);
        first.status(|status| status["ownDeviceStatus"] == "verified");
        second.status(|status| status["ownDeviceStatus"] == "verified");
    }

    /// The SDK keeps the start of the side sorting first, whichever of the
    /// two sent the request.
    fn both_sides_start(test: &str, requester_device: &str, peer_device: &str) {
        let user = registered(test);
        let mut requester = Device::new(&format!("{test}-a"), &user, requester_device);
        let mut peer = Device::new(&format!("{test}-b"), &user, peer_device);
        let flow_id = request_between(&mut requester, &mut peer);
        let flow = peer.flow_in(&flow_id, "requested");
        peer.ok("accept_sas_verification", Device::flow_args(&flow));
        let accepted = peer.flow(|flow| {
            flow["flowId"] == flow_id
                && matches!(flow["state"].as_str(), Some("ready" | "readyToCompare"))
        });
        if accepted["canStart"] == true {
            let started = peer.send("start_sas_comparison", Device::flow_args(&accepted));
            assert!(started.get("ok").is_some(), "{started}");
        }
        let theirs = peer.flow_in(&flow_id, "readyToCompare");
        let ours = requester.flow_in(&flow_id, "readyToCompare");
        assert_eq!(ours["emojis"], theirs["emojis"]);
        confirm(&mut requester, &flow_id);
        confirm(&mut peer, &flow_id);
        requester.flow_in(&flow_id, "done");
        peer.flow_in(&flow_id, "done");
    }

    #[test]
    #[ignore = "needs a homeserver"]
    fn starting_on_both_sides_completes_when_the_requester_wins() {
        both_sides_start("glare-requester", "AAAFIRST", "ZZZSECOND");
    }

    #[test]
    #[ignore = "needs a homeserver"]
    fn starting_on_both_sides_completes_when_the_peer_wins() {
        both_sides_start("glare-peer", "ZZZFIRST", "AAASECOND");
    }

    #[test]
    #[ignore = "needs a homeserver"]
    fn cancelling_a_request_tells_the_peer() {
        let user = registered("cancel");
        let mut first = Device::new("cancel-first", &user, "FIRST");
        let mut second = Device::new("cancel-second", &user, "SECOND");
        let flow_id = request_between(&mut first, &mut second);
        let flow = first.flow_in(&flow_id, "requested");
        first.ok("cancel_sas_verification", Device::flow_args(&flow));

        let ours = first.flow_in(&flow_id, "cancelled");
        assert_eq!(ours["cancellation"]["cancelledByUs"], true);
        assert_eq!(ours["cancellation"]["code"], "user");
        let theirs = second.flow_in(&flow_id, "cancelled");
        assert_eq!(theirs["cancellation"]["cancelledByUs"], false);
        assert_eq!(theirs["cancellation"]["code"], "user");

        first.ok("dismiss_sas_verification", Device::flow_args(&ours));
        first.status(|status| flow_of(status, &|flow| flow["flowId"] == flow_id).is_none());
    }

    #[test]
    #[ignore = "needs a homeserver"]
    fn a_reported_mismatch_verifies_nobody() {
        let user = registered("mismatch");
        let mut first = Device::new("mismatch-first", &user, "FIRST");
        let mut second = Device::new("mismatch-second", &user, "SECOND");
        let flow_id = request_between(&mut first, &mut second);
        let flow = second.flow_in(&flow_id, "requested");
        second.ok("accept_sas_verification", Device::flow_args(&flow));
        compare(&mut first, &mut second, &flow_id);
        let flow = first.flow_in(&flow_id, "readyToCompare");
        first.ok("mismatch_sas_verification", Device::flow_args(&flow));

        let ours = first.flow_in(&flow_id, "cancelled");
        assert_eq!(ours["cancellation"]["code"], "mismatchedSas");
        let theirs = second.flow_in(&flow_id, "cancelled");
        assert_eq!(theirs["cancellation"]["code"], "mismatchedSas");
        let status = first.ok("verification_status", json!({}));
        let devices = status["devices"].as_array();
        let peer = devices
            .into_iter()
            .flatten()
            .find(|device| device["deviceId"] == "SECOND");
        assert_eq!(
            peer.map(|device| &device["isVerified"]),
            Some(&json!(false))
        );
    }

    /// The machine allows one request per user at a time, and rather than
    /// choosing one it ends both.
    #[test]
    #[ignore = "needs a homeserver"]
    fn two_requests_to_the_same_user_end_each_other() {
        let user = registered("concurrent");
        let mut first = Device::new("concurrent-first", &user, "FIRST");
        let mut second = Device::new("concurrent-second", &user, "SECOND");
        let mut third = Device::new("concurrent-third", &user, "THIRD");
        let to_second = request_between(&mut first, &mut second);
        // Its cancel can come along with it, so it may never look requested.
        first.knows_device("THIRD");
        let to_third = first.ok("start_sas_verification", json!({ "deviceId": "THIRD" }));
        assert_ne!(to_second, to_third);
        for flow_id in [&to_second, &to_third] {
            let flow = first.flow_in(flow_id, "cancelled");
            assert!(flow["cancellation"].is_object());
        }
        second.flow_in(&to_second, "cancelled");
        third.flow_in(&to_third, "cancelled");
    }

    #[test]
    #[ignore = "needs a homeserver"]
    fn users_verify_each_other_in_their_direct_room() {
        let requester_user = registered("dm-a");
        let peer_user = registered("dm-b");
        let mut requester = Device::new("dm-a", &requester_user, "REQUESTER");
        let mut peer = Device::new("dm-b", &peer_user, "PEER");
        direct_chat(&mut requester, &mut peer);

        let peer_id = peer.user_id.clone();
        let flow_id = requester.ok("start_user_verification", json!({ "userId": peer_id }));
        let flow = peer.flow_in(&flow_id, "requested");
        peer.ok("accept_sas_verification", Device::flow_args(&flow));
        compare(&mut requester, &mut peer, &flow_id);
        confirm(&mut requester, &flow_id);
        confirm(&mut peer, &flow_id);
        requester.flow_in(&flow_id, "done");
        peer.flow_in(&flow_id, "done");
        let status = requester.ok("user_verification_status", json!({ "userId": peer_id }));
        assert_eq!(status["status"], "verified");
    }

    #[test]
    #[ignore = "needs a homeserver"]
    fn a_request_to_a_stranger_makes_their_direct_room() {
        let requester_user = registered("newdm-a");
        let peer_user = registered("newdm-b");
        let mut requester = Device::new("newdm-a", &requester_user, "REQUESTER");
        let mut peer = Device::new("newdm-b", &peer_user, "PEER");
        let peer_id = peer.user_id.clone();
        let flow_id = requester.ok("start_user_verification", json!({ "userId": peer_id }));
        assert_eq!(requester.flow_in(&flow_id, "requested")["weStarted"], true);

        let invited = peer.event("own_membership_changed", |event| {
            event["data"]["membership"] == "invited"
        });
        let room = &invited["data"]["roomId"];
        let requester_token = token(&mut requester);
        let path = format!(
            "/_matrix/client/v3/user/{}/account_data/m.direct",
            requester.user_id
        );
        let direct = http("GET", &path, &requester_token, &json!({}));
        assert_eq!(direct[&peer_id], json!([room]));
    }

    #[test]
    #[ignore = "needs a homeserver"]
    fn verifying_after_the_backup_exists_shares_its_key() {
        let user = registered("share");
        let mut first = Device::new("share-first", &user, "FIRST");
        first.ok("enable_backup", json!({}));
        first.status(|status| status["keyBackupState"] == "active");
        let mut second = Device::new("share-second", &user, "SECOND");
        second.status(|status| status["keyBackupState"] == "missingKey");
        verify_devices(&mut first, &mut second);
        second.status(|status| status["keyBackupState"] == "active");
    }

    #[test]
    #[ignore = "needs a homeserver"]
    fn a_backup_created_after_verifying_is_pushed_to_the_verified_device() {
        let user = registered("push");
        let mut first = Device::new("push-first", &user, "FIRST");
        let mut second = Device::new("push-second", &user, "SECOND");
        verify_devices(&mut first, &mut second);
        first.ok("wait_for_backup_key_request", json!({}));
        second.ok("wait_for_backup_key_request", json!({}));
        first.ok("create_key_backup", json!({}));
        second.status(|status| status["keyBackupState"] == "active");
    }

    #[test]
    #[ignore = "needs a homeserver"]
    fn a_pushed_key_waits_for_a_device_that_is_away() {
        let user = registered("away");
        let mut first = Device::new("away-first", &user, "FIRST");
        let mut second = Device::new("away-second", &user, "SECOND");
        verify_devices(&mut first, &mut second);
        second.ok("wait_for_backup_key_request", json!({}));
        second.ok("stop_sync", json!({}));
        first.ok("create_key_backup", json!({}));
        second.ok("start_sync", json!({}));
        second.status(|status| status["keyBackupState"] == "active");
    }

    #[test]
    #[ignore = "needs a homeserver"]
    fn the_recovery_key_opens_the_backup_on_a_new_device() {
        let user = registered("recover");
        let mut first = Device::new("recover-first", &user, "FIRST");
        let key = first.ok("enable_backup", json!({}));
        first.status(|status| status["recoveryState"] == "enabled");
        let mut second = Device::new("recover-second", &user, "SECOND");
        second.status(|status| status["recoveryState"] == "incomplete");
        let wrong = second.send(
            "recover_with_key",
            json!({ "recoveryKey": "EsTc not a key" }),
        );
        assert!(wrong.get("error").is_some(), "{wrong}");
        second.ok("recover_with_key", json!({ "recoveryKey": key }));
        let status = second.status(|status| {
            status["recoveryState"] == "enabled" && status["keyBackupState"] == "active"
        });
        assert_eq!(status["ownDeviceStatus"], "verified");
    }

    #[test]
    #[ignore = "needs a homeserver"]
    fn a_recovered_device_gets_the_room_keys_of_the_backup() {
        let user = registered("room-keys");
        let contact = registered("room-keys-contact");
        let mut first = Device::new("room-keys-first", &user, "FIRST");
        let mut other = Device::new("room-keys-contact", &contact, "CONTACT");
        let room = direct_chat(&mut first, &mut other);
        let contact_id = other.user_id.clone();
        let flow_id = first.ok("start_user_verification", json!({ "userId": contact_id }));
        other.flow_in(&flow_id, "requested");
        let key = first.ok("enable_backup", json!({}));
        first.ok("upload_room_keys", json!({}));

        // Not syncing: a message it can't read would fetch the key by itself,
        // and the download below would have nothing new to tell of.
        let mut second = Device::signed_in("room-keys-second", &user, "SECOND");
        let without_access = second.ok("download_room_keys", json!({ "roomId": room }));
        assert_eq!(without_access, Value::Null);
        second.ok("recover_with_key", json!({ "recoveryKey": key }));
        let imported = second.ok("download_room_keys", json!({ "roomId": room }));
        assert_eq!(imported, 1);
    }

    #[test]
    #[ignore = "needs a homeserver"]
    fn resetting_the_recovery_key_retires_the_old_one() {
        let user = registered("reset-backup");
        let mut device = Device::new("reset-backup", &user, "FIRST");
        let first_key = device.ok("enable_backup", json!({}));
        let second_key = device.ok("reset_backup", json!({}));
        assert_ne!(first_key, second_key);
        device.status(|status| {
            status["recoveryState"] == "enabled" && status["keyBackupState"] == "active"
        });
        let mut other = Device::new("reset-backup-other", &user, "SECOND");
        let stale = other.send("recover_with_key", json!({ "recoveryKey": first_key }));
        assert!(stale.get("error").is_some(), "{stale}");
        other.ok("recover_with_key", json!({ "recoveryKey": second_key }));
    }

    #[test]
    #[ignore = "needs a homeserver"]
    fn enabling_backup_keeps_the_backup_of_another_device() {
        let user = registered("keep");
        let mut first = Device::new("keep-first", &user, "FIRST");
        first.ok("create_key_backup", json!({}));
        let version = backup_version(&mut first)["version"].clone();
        let mut second = Device::new("keep-second", &user, "SECOND");
        let refused = second.send("enable_backup", json!({}));
        assert!(refused.get("error").is_some(), "{refused}");
        assert_eq!(backup_version(&mut second)["version"], version);
    }

    #[test]
    #[ignore = "needs a homeserver"]
    fn a_new_device_never_replaces_the_identity() {
        let user = registered("identity");
        let mut first = Device::new("identity-first", &user, "FIRST");
        let master = master_key(&mut first);
        assert!(master.is_object(), "no identity after the first login");
        let mut second = Device::new("identity-second", &user, "SECOND");
        assert_eq!(master_key(&mut second), master);
    }

    #[test]
    #[ignore = "needs a homeserver"]
    fn resetting_the_identity_with_the_password_replaces_it() {
        let user = registered("reset");
        let mut first = Device::new("reset-first", &user, "FIRST");
        let mut second = Device::new("reset-second", &user, "SECOND");
        verify_devices(&mut first, &mut second);
        let old = master_key(&mut first);

        let step = first.ok("start_identity_reset", json!({}));
        assert_eq!(step["kind"], "passwordRequired", "{step}");
        let wrong = first.ok(
            "submit_identity_reset_password",
            json!({ "password": "nope" }),
        );
        assert_eq!(wrong["passwordRejected"], true, "{wrong}");
        assert_eq!(master_key(&mut first), old);
        let done = first.ok(
            "submit_identity_reset_password",
            json!({ "password": PASSWORD }),
        );
        assert_eq!(done["kind"], "done", "{done}");
        assert_ne!(master_key(&mut first), old);
        first.status(|status| status["ownDeviceStatus"] == "verified");
        second.status(|status| status["ownDeviceStatus"] == "unverified");
    }

    fn reset_identity(device: &mut Device) {
        device.ok("start_identity_reset", json!({}));
        let done = device.ok(
            "submit_identity_reset_password",
            json!({ "password": PASSWORD }),
        );
        assert_eq!(done["kind"], "done", "{done}");
    }

    /// The status of `user` once an update of their identity has come by.
    fn status_after_change(device: &mut Device, user: &str, wanted: &str) {
        loop {
            let status = device.ok("user_verification_status", json!({ "userId": user }));
            if status["status"] == wanted {
                return;
            }
            device.event("user_identities_changed", |event| {
                event["data"]["userIds"].to_string().contains(user)
            });
        }
    }

    #[test]
    #[ignore = "needs a homeserver"]
    fn a_changed_identity_stands_out_until_acknowledged() {
        let watcher_user = registered("pin-a");
        let changer_user = registered("pin-b");
        let mut watcher = Device::new("pin-a", &watcher_user, "WATCHER");
        let mut changer = Device::new("pin-b", &changer_user, "CHANGER");
        direct_chat(&mut watcher, &mut changer);
        let changer_id = changer.user_id.clone();
        status_after_change(&mut watcher, &changer_id, "unverified");

        reset_identity(&mut changer);
        status_after_change(&mut watcher, &changer_id, "pinViolation");

        watcher.ok(
            "acknowledge_identity_change",
            json!({ "userId": changer_id }),
        );
        status_after_change(&mut watcher, &changer_id, "unverified");
    }

    #[test]
    #[ignore = "needs a homeserver"]
    fn a_verified_contact_resetting_stands_out_until_the_verification_is_withdrawn() {
        let watcher_user = registered("violation-a");
        let changer_user = registered("violation-b");
        let mut watcher = Device::new("violation-a", &watcher_user, "WATCHER");
        let mut changer = Device::new("violation-b", &changer_user, "CHANGER");
        direct_chat(&mut watcher, &mut changer);
        let changer_id = changer.user_id.clone();
        let flow_id = watcher.ok("start_user_verification", json!({ "userId": changer_id }));
        let flow = changer.flow_in(&flow_id, "requested");
        changer.ok("accept_sas_verification", Device::flow_args(&flow));
        compare(&mut watcher, &mut changer, &flow_id);
        confirm(&mut watcher, &flow_id);
        confirm(&mut changer, &flow_id);
        watcher.flow_in(&flow_id, "done");
        status_after_change(&mut watcher, &changer_id, "verified");

        reset_identity(&mut changer);
        status_after_change(&mut watcher, &changer_id, "verificationViolation");

        watcher.ok(
            "acknowledge_identity_change",
            json!({ "userId": changer_id }),
        );
        status_after_change(&mut watcher, &changer_id, "unverified");
    }
}
