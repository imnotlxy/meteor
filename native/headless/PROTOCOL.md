# Headless command protocol

`meteor-headless` is a Meteor client without a user interface, for tests and tools. It runs the same commands and emits the same events as the app: a command goes through the dispatcher behind `meteor_account_command`, and an event is what the Dart port would have received. A tool driving it therefore sees what the app's Dart side sees.

The envelope types are `CommandEnvelope`, `ResponseEnvelope` and `EventEnvelope` in `native/meteor-dto/src/envelope.rs`. This document and those types change together, and `PROTOCOL_VERSION` is raised with any change a client has to follow.

## Process model

One process is one client. The hub keeps process-wide state, so two clients cannot share a process; a test with two devices starts two processes with two data directories. One client can hold several accounts.

## Transport

The client writes to the process's **stdin** and reads from its **stdout**, one JSON object per line, UTF-8, terminated by `\n`. A line never contains a raw newline, because JSON escapes it. **stderr** carries free-form logs, is not part of the protocol, and must be drained or discarded.

Pipes were chosen over a socket for these reasons:

- The parent owns the process's whole lifetime: there is no port or socket path to allocate, leak or collide, and many clients can run in parallel without coordination.
- End of stdin tells the process that its parent is gone, even if the parent was killed.
- There is exactly one connection, so the protocol needs no connection handling. Any language with a subprocess API and a JSON parser can drive it.

Nothing but protocol lines is written to stdout. Each line is written whole, so lines from concurrent commands never interleave.

## Flow control

Lines are never dropped, merged or reordered. A client that reads slowly slows the process down, in this order of mechanism:

- **Writer:** one dedicated thread owns stdout and is the only thing that ever waits on the pipe. Runtime threads never do a blocking write, so a full pipe cannot stop an account's work directly.
- **Output queue:** lines go through a queue with a fixed limit. Handing a line to the queue never blocks and never fails; the limit takes effect at the gates below.
- **Commands in flight:** at most a fixed number of commands run at once, and at least 64. The limits are constants of the implementation, not part of the protocol.
- **Saturation:** when the output queue is at its limit, it schedules no new work: a line read from stdin waits at the gate without being acted on, holding its place among the commands in flight, and each background loop, such as an account's sync, waits before its next round. When the commands in flight are at their limit, the process stops reading stdin, so a full queue stops reading too, at most that many lines later. Reading and scheduling resume when the queue drains. Work already past a gate finishes and its lines are queued, so the queue can exceed the limit by what those units emit, and no further.
- **Background loops:** a loop awaits `Account::room_for_events` between rounds; that is the gate.
- **Locks:** a gate is a suspension point between units of work, where the task holds no account, store or crypto lock, including the crypto store lease. Nothing waits for output while holding one, so a stalled client cannot block a notification process on the same data directory.

An implementation whose background work has no such point between rounds gates commands only; its queue then grows while the client does not read.

For the client this means: read stdout on its own thread or task, independently of writing stdin. Writing to stdin may block while the process is saturated, and only reading stdout resolves that. A `shutdown` written at that point waits its turn; SIGTERM and closing stdin do not.

## Lines

A line from the process is a response if it has an `id` key and an event if it has an `event` key. Clients ignore keys they do not know.

### Command

```json
{"id":1,"cmd":"send_message","accountId":"k3j9","args":{"roomId":"!r:example.org","body":"hi","mentions":[]}}
```

| Key | Type | Required | Meaning |
|---|---|---|---|
| `id` | integer, 0 to 2^53 − 1 | yes | Chosen by the client, unique among commands in flight. The response carries it. |
| `cmd` | string | yes | The snake_case command name. |
| `accountId` | string | no | The account to run on. See [Accounts](#accounts). |
| `args` | object | no | The command's camelCase arguments, `{}` if absent. |
| `payload` | string | no | Standard padded base64 of the byte payload, for commands that upload bytes. |

Command names and arguments are those of the app, defined by the table in `native/hub/src/ffi/commands/table.rs` and the argument structs in `native/meteor-dto/src/commands/`. Commands that exist only in this protocol are listed under [Process commands](#process-commands), and two commands differ from the app's, see [Differences from the app](#differences-from-the-app).

### Response

Exactly one response follows each command. A success has `ok`, a failure has `error`, never both:

```json
{"id":1,"ok":null}
{"id":2,"ok":{"accounts":[]}}
{"id":3,"ok":null,"bytes":"iVBORw0KGgo="}
{"id":4,"error":{"code":"notPorted","message":"Command room_threads is not ported"}}
```

| Key | Type | Meaning |
|---|---|---|
| `id` | integer or null | The command's `id`. `null` only for a line that could not be read as a command, see below. |
| `ok` | any JSON | The command's result. `null` for a command without one; the key is still present. |
| `bytes` | string | Standard padded base64 of the bytes a media command returned. Absent otherwise. |
| `error.code` | string | One of the [error codes](#error-codes). |
| `error.message` | string | English details for logs. Tools classify failures by `code`, never by this text. |

Commands run concurrently: the process reads the next line without waiting for the previous command, and responses can arrive in any order. A client that needs an order waits for one response before sending the next command.

A line that is not valid JSON, or lacks a valid `id` or `cmd`, gets `{"id":null,"error":{"code":"invalid","message":"..."}}`, or carries the `id` if one could be read. The process keeps running.

### Event

```json
{"event":"timeline_changed","accountId":"k3j9","data":{"timelineKey":"!r:example.org","revision":12}}
{"event":"session_restored","accountId":null,"data":true}
```

| Key | Type | Meaning |
|---|---|---|
| `event` | string | The event name. |
| `accountId` | string or null | The account it belongs to, `null` for an event of the whole app. The key is always present. |
| `data` | any JSON | The event's payload, exactly the JSON the Dart port receives. |

Events reach stdout in the order they were emitted. They are not ordered against responses: the event a command caused can come before or after its response, so a tool waits for the condition it needs rather than for a position in the stream.

Event names and payloads are those of the `events!` lists in `native/meteor-matrix/src/accounts/events.rs`:

| Scope | Events |
|---|---|
| App (`accountId` null) | `foreground_account`, `session_restored`, `login_completed`, `browser_login_finishing`, `logged_out`, `account_switching`, `accounts_changed`, `media_file_progress`, `qr_login_progress`, `desktop_notification`, `desktop_call_pressed`, `unified_push` |
| Account | `sync_state`, `search_index_coverage`, `room_list_changed`, `room_details_changed`, `image_packs_changed`, `space_list`, `space_room_list`, `presence_changed`, `ignored_users`, `notification_defaults`, `recent_emoji`, `media_preview_config`, `verification_status`, `timeline_changed`, `timeline_history_gap`, `typing_users`, `room_identity_warnings`, `user_identities_changed`, `knock_requests`, `call_session`, `incoming_calls`, `call_log_changed`, `call_media_key`, `own_membership_changed`, `pinned_messages`, `room_key_download`, `transfer_updated`, `transfer_removed`, `account_unread`, `notification` |

The one event of this protocol alone is `ready`, see [Startup](#startup).

`notification` carries what the client says to tell of an event sync brought, as `{ "action", "notification" }`: `action` is `tell` for an event nothing told of before, `replace` for one told of that reads differently now, and `withdraw` for one that is nothing to tell of after all. `notification` is all that shows of it, with `status`, `title`, `body` and the rest of `PushNotificationData` in `native/meteor-dto/src/push.rs`.

`desktop_notification`, `desktop_call_pressed` and `unified_push` come only on Linux, and only to a client that asked for the desktop's notifications (`desktop_notifications_start`) or for UnifiedPush (`unified_push_*`): the session bus of the process is used for both, as in the app. Once a client said what it knows of its window with `desktop_set_presence`, Rust shows what `notification` tells of on the desktop itself. Their payloads are `DesktopNotificationEventData`, `DesktopCallPressData` and `UnifiedPushEventData` in `native/meteor-dto/src/desktop.rs`.

## Accounts

An `accountId` is the opaque id of a signed-in account on this device: the `id` in the result of `list_accounts`. It is not the Matrix user ID, and tools must not derive anything from it. It stays the same across restarts on one data directory.

- A command without `accountId` runs on the foreground account. Commands of the app as a whole, such as `configure_storage`, `login` and `list_accounts`, take none.
- A command naming an account this client does not know fails with `notFound`. One naming an account that ran in this process and has ended fails with `sessionEnded`.
- A command that needs an account while there is none fails with `sessionEnded`.
- A command that lets go of something the account holds succeeds with nothing to do once the account has ended or while there is none, because everything the account held went with it: `timeline_close`, `thread_timeline_close`, `focused_timeline_close`, `message_media_file_release`, `message_search_cancel`, `close_space_room_list` and `cancel_identity_reset`. Naming an unknown account still fails.
- `foreground_account` carries the id of the account now in front, or `null`. It comes before every other event about the change, and again on a repeated `configure_storage`.
- Every signed-in account runs at once, whichever is in front: a second `login` or a `switch_account` stops none, and an account's events name it in front or not. Its connections wait for `start_sync` naming it. `accounts_changed` says that an account other than the one in front started, ended or lost its session; one that lost its session stays listed with `needsSignIn`. `account_unread` carries an account's totals, which `list_accounts` lists as well.
- An implementation that runs one account at a time treats the running account as the only known one: naming another fails with `notFound`, and `switch_account` changes which one runs.

## Error codes

`error.code` is the wire name of `ErrorCode` in `native/meteor-dto/src/error.rs`, the same name Dart's `HubErrorCode` parses, except for `notPorted`, which only this protocol tells apart. New codes can appear; a client treats a code it does not know like `unknown`.

| Code | Meaning |
|---|---|
| `network` | The homeserver could not be reached. |
| `timeout` | A request timed out. |
| `rateLimited` | The homeserver rate-limited a request. |
| `forbidden` | Missing permission, or the session is no longer valid. |
| `sessionEnded` | The session the command was issued in has ended, or no account is running. |
| `notFound` | The room, event, account or other target does not exist. |
| `tooLarge` | An upload exceeds the homeserver's limit. |
| `unsupported` | The homeserver lacks a feature Meteor needs. |
| `server` | The homeserver failed (5xx) or answered with something unreadable. |
| `invalid` | Bad local input, or a request the homeserver rejected as invalid. |
| `incorrectPassword` | The homeserver turned down the password. |
| `userDeactivated` | The login was turned down: the account is deactivated. |
| `userLocked` | The login was turned down: the account is locked. |
| `loginCancelled` | The user cancelled a browser login. |
| `accountExists` | The login reached an account already signed in here. |
| `accountInUse` | The account is open already, usually in another running process. |
| `refreshTokensRequired` | The homeserver insists on refresh tokens for a password login. |
| `needsSignIn` | The account's session cannot start again; only a new login brings it back. |
| `wrongAccount` | A login meant to bring an account back reached another one. |
| `folderExists` | Another room folder already has that name. |
| `metadataNotRemovable` | An image cannot be sent without its metadata unless the original is requested. |
| `addressInUse` | The room address belongs to another room. |
| `invalidServerAddress` | The input cannot be a server name or homeserver URL. |
| `serverNotFound` | The server name does not resolve. |
| `notMatrixServer` | A server answered, but not as a Matrix homeserver. |
| `syncKeepsFailing` | The homeserver answers, yet sync requests keep failing. |
| `notPorted` | No handler answers to the command: this build does not implement it, or it does not exist. |
| `unknown` | Anything else. |

`notPorted` is what lets a tool run the same workload against builds of different completeness: it is a typed answer, never a silent success, and tools can report it apart from a real failure.

## Process commands

These are served by the process itself rather than by the app's dispatcher, because the app reaches them through something other than `meteor_account_command`.

| Command | Arguments | Result |
|---|---|---|
| `shutdown` | none | `null`, see [Shutdown](#shutdown). |
| `room_list` | none, plus the command's `accountId` | The account's room list, a list of `RoomSummaryData` objects in the order of their room IDs, empty while the account has no session. This is what the app reads through `meteor_room_list_snapshot`; `room_list_changed` carries `{"revision":n,"wholeList":bool}` when it has a new revision. |
| `timeline_snapshot` | `timelineKey`: a room ID or thread timeline key, plus the command's `accountId` | `null` if no snapshot is published, otherwise `{"revision":n,"readMarkerIndex":n or null,"items":[...]}`. Each item is a `ChatMessageData` object, oldest first. This is what the app reads through `meteor_account_timeline_snapshot`. |
| `fetch_notification` | `dataDir`, `roomId`, `eventId`, optional `accountId` argument | A `PushNotificationData` object, or `null` if it could not be resolved. Same as `meteor_fetch_notification`. |
| `notification_action` | `dataDir`, `roomId`, optional `accountId`, `readUpTo` and `reply` arguments | `{"replySent":bool}`. Same as `meteor_notification_action`. |
| `start_sync` | none, plus the command's `accountId` | `null`, see [Sync](#sync). |
| `stop_sync` | none, plus the command's `accountId` | `null`, once nothing of the account is connected any more. See [Sync](#sync). |
| `access_token` | none, plus the command's `accountId` | `{"accessToken":"..."}`, the account's current token, for a test proxy to tell clients apart. It exists only in this protocol, and the process never writes it to a log. |
| `create_key_backup` | none, plus the command's `accountId` | `null`, once a new key backup exists on the server, without secret storage, so that only devices this one tells know its key. The app's commands always pair a backup with secret storage. |
| `upload_room_keys` | none, plus the command's `accountId` | `null`, once every room key the device holds is in the enabled backup. The app uploads in the background and has no such point to wait for. |
| `download_room_keys` | `roomId`, plus the command's `accountId` | The number of the room's keys in the backup that the device did not have, or `null` if it has no access to a backup. |
| `wait_for_backup_key_request` | none, plus the command's `accountId` | `null`, once another device of the account has asked this one for the backup key, right away if it already has. Holds one of the commands in flight until then. |

`fetch_notification` and `notification_action` need no `configure_storage`, like the C entry points they stand for, which run in processes that show pushes. Running them in a separate process on the data directory of a live client is how a tool exercises that case. They block for as long as the entry points do, and other commands keep running meanwhile. In these two commands `accountId` is an argument inside `args`, as in the C entry points, and may be absent.

### Differences from the app

| Command | Difference |
|---|---|
| `login` | Takes an optional `deviceId`, the device to sign in as. The app never sends it. Starts no sync, and answers once the device's keys had their chance to reach the server, see [Sync](#sync). |
| `send_message` | Answers once the homeserver has accepted the message, with `{"eventId":"$..."}`, or with an error if sending failed. The app's command answers when the message is queued, and has no result. |

### Sync

The app connects an account as soon as it can. Here an account connects only on `start_sync`, so that a test can have a device exist on the server that hears nothing yet: keys others send it stay on the server until it asks for them.

- `login` signs in and uploads the device's keys, which needs no sync. Others can find the device once `login` has answered, unless the upload failed, which only logs to stderr and gets its next chance after sync has recovered. An account brought back by `configure_storage` does not connect by itself either.
- `start_sync` answers at once, and `sync_state` tells how it goes. It does nothing on an account that is connected.
- `stop_sync` answers once the connections are down, and does nothing on an account that is not connected. Nothing is lost: the next `start_sync` goes on from what was stored. `sync_state` goes back to `updating`, so that the next `idle` means the account has caught up again.
- Commands work on what is stored meanwhile, and those that go to the server go there all the same.

#### Version 2

A client written for both versions reads `protocolVersion` in `ready`. In version 2, `login` and `configure_storage` also start sync, and `start_sync` and `stop_sync` answer `notPorted`, so that such a client skips `start_sync`, and can't have a device that hears nothing yet. Nothing else changed between the two.

#### Version 3

Version 3 sends the room list itself as events: `room_list` with every row whenever a room is new or gone and on a switch, `room_summary` with the row of a room that changed. Version 4 sends `room_list_changed` instead, after which a client asks for the list with the `room_list` command. Nothing else changed between the two.

### Messages in `timeline_snapshot`

An item is a `ChatMessageData` object, which has these keys for tools:

| Key | Meaning |
|---|---|
| `shield` | Present if something speaks against the message's authenticity: `{"colour":"grey" or "red","code":...}`, the code being one of `authenticityNotGuaranteed`, `unknownDevice`, `unsignedDevice`, `unverifiedIdentity`, `verificationViolation`, `mismatchedSender` and `sentInClear`. Absent for a message that is fine, a local echo, an undecryptable message and any message of an unencrypted room. Unverified senders count as fine, as in the lax check of the crypto library. |
| `content.kind` | What the message is: `text`, `notice`, `emote`, `image`, `sticker`, `video`, `audio`, `voice`, `file`, `poll`, `call`, `roomEvent`, `redacted`, or `unableToDecrypt` for a message that cannot be read at the moment. The other keys of `content` depend on the kind, e.g. `content.file.name` for a file or video, `content.image.source` for an image. |
| `content.event.targetId` | For `roomEvent`, the user a membership change applies to, where `content.event.targetName` is the name the app shows. Absent from other room events. |
| `decryption` | Present if and only if `content.kind` is `unableToDecrypt`. `decrypting` while the client downloads missing keys or retries decryption for that room; `failed` once no attempt is running. |

`decryption` is only in this command's result, because it is worked out when the snapshot is read. Each attempt ends with a `room_key_download` event for the room, sent after the state left `decrypting`. A tool that needs a settled state reads the snapshot, and on `decrypting` waits for that event and reads it again.

`failed` says that the client has tried, not that it gave up: if a key arrives later, the message changes and `timeline_changed` follows.

## Lifecycle

### Startup

```text
meteor-headless
```

The process takes no required arguments and creates no files until told where to. As soon as it reads commands, it writes one line:

```json
{"event":"ready","accountId":null,"data":{"protocolVersion":4}}
```

A client waits for `ready`, checks `protocolVersion`, and stops if it differs from the versions it was written for. Commands written earlier are not lost, but a client has no reason to send them.

Then, as in the app, the first command is `configure_storage` with a `dataDir`. It restores the signed-in accounts found there and answers once that is done; `session_restored` tells how it ended. Every other command that touches an account comes after it. A fresh data directory is a client with no accounts: `session_restored` carries `false`, and `login` signs one in.

Exit status of a process that fails to start is non-zero, with the reason on stderr and no `ready` line.

### Shutdown

Either of these ends the process cleanly:

- The `shutdown` command. Its response is written before the process stops.
- End of stdin. There is no response to write.

On clean shutdown the process, in this order:

1. Stops reading commands and starting them.
2. Cancels the commands in flight and waits until they are gone, which releases what they hold. They get no response; what they had durably queued, such as messages in the send queue, continues at the next start.
3. Stops all accounts' sync and work and releases its locks.
4. Flushes stdout and exits with status 0.

It does not sign out. Nothing is written to stdout after the `shutdown` response. The flush needs the client to go on reading stdout.

A command that blocks a thread, such as `fetch_notification`, can't be interrupted: it is abandoned like the others, nothing waits for it, and its thread ends with the process.

SIGTERM behaves like end of stdin.

The end of stdin does not depend on the gates: a saturated process notices it without reading. On Unix that holds however full the process is; elsewhere it notices only when it reads again. While there are free slots, the lines already in the pipe are read first, but as with any other end, what has no response yet by then is abandoned. So a client that wants its responses keeps stdin open until they came.

### `kill -9`

SIGKILL is supported at any moment, and tests rely on it. The guarantees are:

- **On disk:** nothing that was committed is lost and nothing is left half-written. A new process on the same data directory starts normally, with the same accounts and `accountId`s, and resumes queued work. No cleanup step is needed in between.
- **File locks:** these belong to the process in the operating system. They are gone when it is, and a restart does not wait for them.
- **Crypto store lease:** this lock is a row in the crypto store with a holder name and an expiry, so it outlives the process. A process with the same holder name, such as the restarted client, takes it back at once. Any other holder, such as a notification process, gets it once the lease has expired. See [Recovery of the crypto lease](#recovery-of-the-crypto-lease).
- **On the pipe:** the last line may be cut off. A client discards an incomplete final line, and treats every command without a response as of unknown outcome: it may or may not have taken effect.

A build with fault injection can also end itself this way at a chosen point, which the parent sees as death by signal 9, without a final line. This is selected by the environment and takes no part in the protocol.

### Recovery of the crypto lease

The holder renews the lease while it works, and the duration is the one the crypto library sets (`LEASE_DURATION_MS`). After a `kill -9`, the lease stays in the database until it expires. Waiting for it is the library's own lock acquisition, so:

- This protocol adds no timeout, grace period or retry limit of its own.
- Nothing clears a lease by hand, at startup or in a test. A lease cannot tell a dead holder from a live one, and clearing it would break mutual exclusion with a notification process that is still running.
- Starting a process is never delayed by a lease. Only work that needs the crypto store waits, and only behind another holder's unexpired lease.

Crash tests follow this. After killing a process they start the next one right away and wait for the condition they verify, such as an event or a decrypted message, with no sleep for the lease. They cover both orders: the same holder restarting, and another holder arriving while the dead process's lease is still in the database, which must succeed once it expires. They do not assert that every lock is free the moment the process is gone.

### Two processes on one data directory

A data directory belongs to one client. Pointing a second process's `configure_storage` at a live client's directory is not supported, and what happens depends on the build. With account locks, the second process cannot open an account the first has open, and a command that tries gets `accountInUse`. Only `fetch_notification` and `notification_action` are meant to run alongside a live client.

The test suite in `tests/protocol.rs` runs against any build; its header says how to point it at one and at a homeserver.

## Example

```text
←  {"event":"ready","accountId":null,"data":{"protocolVersion":4}}
→  {"id":1,"cmd":"configure_storage","args":{"dataDir":"/tmp/client-a"}}
←  {"id":1,"ok":null}
←  {"event":"session_restored","accountId":null,"data":false}
→  {"id":2,"cmd":"login","args":{"homeserverUrl":"http://localhost:8008","username":"alice","password":"secret"}}
←  {"event":"login_completed","accountId":null,"data":{"attempt":null,"success":true,"error":null,"errorCode":null}}
←  {"id":2,"ok":null}
→  {"id":3,"cmd":"start_sync"}
←  {"id":3,"ok":null}
←  {"event":"sync_state","accountId":"k3j9","data":{...}}
→  {"id":4,"cmd":"list_accounts"}
←  {"id":4,"ok":{"accounts":[{"id":"k3j9","userId":"@alice:localhost",...}]}}
→  {"id":5,"cmd":"shutdown"}
←  {"id":5,"ok":null}
```

## Testing

`native/headless/tests/protocol.rs` runs this protocol against a build from the outside. Which group runs depends on what the build has; where the homeserver is, is configured apart from that.

| Group | Holds for | Runs |
| --- | --- | --- |
| `shell::` | every build | by default |
| `integration::` | a build that signs in | only when asked for; fails without what it needs |

`cargo nextest run --workspace` runs `shell::` on the build of the workspace. The integration group runs like this, on a throwaway homeserver with two users:

```sh
METEOR_HEADLESS_HOMESERVER=http://localhost:8100 \
METEOR_HEADLESS_USERS=name:password,name:password \
cargo nextest run -p headless --test protocol --run-ignored only -E 'test(integration::)'
```

`METEOR_HEADLESS_BIN` points the suite at another build. A build from before the migration has no account locks, so that its run says what it left out, as skipped tests. It also speaks version 2, which the suite only accepts for such a build: it signs in without `start_sync` there, because `login` already syncs, and leaves out the tests that need a device without sync:

```sh
METEOR_HEADLESS_BIN=/path/to/meteor-headless \
METEOR_HEADLESS_HOMESERVER=http://localhost:8100 \
METEOR_HEADLESS_USERS=name:password,name:password \
cargo nextest run -p headless --test protocol --run-ignored all --status-level skip \
  -E '(test(shell::) + test(integration::)) - test(account_lock)'
```

`tests/security.rs` runs verification, key backup and recovery between real clients, one process per device. Each test registers users of its own, with a registration token:

```sh
METEOR_HEADLESS_HOMESERVER=http://localhost:8100 \
METEOR_HEADLESS_REGISTRATION_TOKEN=token \
cargo nextest run -p headless --test security --run-ignored only
```

Some tests wait for the lines on stderr that tell a saturated process and an abandoned command, because in those states stdout says nothing by design. They are not protocol, and only those tests read them.
