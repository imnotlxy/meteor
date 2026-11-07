# Meteor Coding Guidelines

## About the Project

Meteor is a Matrix chat client. It utilizes Flutter for performant cross-platform GUI, and its own Rust stack for the Matrix protocol, built on `ruma` for the protocol types and on `matrix-sdk-crypto` with its SQLite store for end-to-end encryption. It does not use `matrix-sdk` or `matrix-sdk-ui`; data directories of the builds that did are imported on first start (`native/meteor-matrix/src/import`).

The crates are in `native/`. `meteor-net` is HTTP, tokens and the session file, `meteor-store` the per-account SQLite store, `meteor-crypto-store` the file `OlmMachine` keeps its state in and the lease over it, `meteor-sync` the sans-IO sliding sync state machine, `meteor-timeline` and `meteor-rules` pure timeline aggregation and Matrix rules, `meteor-dto` what crosses the FFI, and `meteor-matrix` the accounts and everything they do with these. `hub` is only the FFI shell over `meteor-matrix`.

Communication between Dart and Rust goes through a hand-written `dart:ffi` layer: Dart issues commands via `meteor_account_command` (account id + JSON args + optional byte payload, results delivered on a `ReceivePort`), Rust pushes events through the same port (`native/hub/src/ffi/events.rs`), and hot paths like the message timeline are read synchronously via snapshot handles. DTOs are `serde_json` camelCase structs in `native/meteor-dto/src` mirrored by `fromJson` models in `lib/models`. The typed Dart surface is `Hub`/`HubEvents` in `lib/services/native/hub.dart`. These are wired to `meteor-matrix` flows for authentication (login/logout/session restore, several signed-in accounts and switching between them; all of them run on desktop, only the foreground one on mobile, see `SyncPolicy`), room list and sync updates, room discovery and joining, direct chat user search and creation, room creation/invites/members, chat messages (fetch, send, delete, reactions, media, pagination), account info/profile updates, and encryption verification (SAS, key backup, recovery).

The Flutter UI is functional with the following pages: login, room list (adaptive single/two-pane layout), chat room (with message bubbles and compose bar), encryption settings, account settings, room discovery, new direct chat, and new room creation.

## Coding Rules

1. Use `MediaQuery.xxxOf(context)` instead of `MediaQuery.of(context).xxx`.
2. Prefer self-explanatory code over comments. Write comments only to explain "why", not "what". Use meaningful variable and function names instead of comments. Never commit commented-out code.
3. Avoid deeply nested `build()` functions by extracting logical blocks into separate widgets. However, avoid over-fragmenting trivial wrappers (e.g., a single component with some styling) unless they have reuse value or contain significant logic.
4. Avoid time-consuming operations in `build()` functions. Use `FutureBuilder` or `StreamBuilder` for async operations, and `compute()` or isolates for heavy computations.
5. Provide concise introductory comments for public classes and complex components. While internal logic should remain self-explanatory (Rule 2), a high-level summary at the class/file level helps developers quickly establish context and understand the component's role.
6. Always obtain colors from `Theme.of(context).colorScheme` (e.g., `colorScheme.primary`, `colorScheme.surface`). Define custom semantic colors as `ThemeExtension` when the built-in ColorScheme roles are insufficient.
7. Do not hold a `std` or `parking_lot` guard across `.await`. Take the `Arc<Account>` from `AccountManager` in a narrow scope and do all async work with it. `AccountManager::moves` stays locked for a whole account switch, so nothing an account's tasks wait for may take it.
8. `meteor_init` must only install the Dart port and spawn work onto the tokio runtime; never block it. On Flutter hot restart the Rust runtime survives, so one-time initialization (e.g. the `configure_storage` command) must detect the already-initialized state and re-emit current state events instead of failing.
9. The app syncs only via sliding sync, through `meteor-sync` connections, and `native/meteor-matrix/src/runtime/supervision.rs` keeps the rooms and e2ee connections running. Do not add a `/v3/sync` loop, and keep I/O out of `meteor-sync`. A connection's position is saved in the same transaction as the response it belongs to, and the to-device token only in the crypto store along with the Olm changes, so a crash never skips data. Hook post-sync work onto `runtime/room_changes.rs` or the `subscribe_to_*` watchers in `supervision.rs`. Every wait before reconnecting stays short, or as long as the server asked for, and ends early when the user says to try now.
10. Everything that changes Olm state runs under `CryptoDriver::guard()`, and sync data reaches the machine only through `CryptoDriver::receive_sync`, which tells a write the lease refused from one that happened. A guard is a cross-process lease the notification process waits for, so drop it before any retry or backoff wait. A crypto store opens only after `Fence::of` for its directory, as connections opened earlier are not fenced.
11. Whoever finds undecryptable events asks for the keys with `Security::request_room_keys` and reports the stored readable copies with `Security::events_decrypted`, so that timelines, notifications and search share one download scheduler (`crypto/key_downloads.rs`). Do not download from the backup anywhere else.

## Tools

1. You don't need to re-write a whole source file if only a small part of it requires being changed.
2. There is no code generation for the FFI layer. When adding a command, add its arg struct and `dispatch` arm in its domain file under `native/hub/src/ffi/commands/`, a typed wrapper in `lib/services/native/hub.dart`, and keep the DTO in `native/meteor-dto/src` and the Dart `fromJson` model in sync. For events, add an emitter in `native/hub/src/ffi/events.rs` and a stream in `HubEvents`. `native/hub/src/ffi/dart_surface.json` lists both for the Rust tests, which check them against what answers and produces them; `UPDATE_DART_SURFACE=1 flutter test test/services/native/dart_surface_test.dart` writes it anew.
3. Flutter builds the Rust crates through Dart build hooks (`hook/build.dart` with `packages/meteor_cargo`), not cargokit; see "Building the Rust library" in `README.md` for the required Rust targets and why environment variables for cargo go into the `[env]` table of a Cargo configuration file.
4. Run Rust tests from the repository root with `cargo nextest run --workspace`, and never with plain `cargo test`: hub and `meteor-matrix` keep process-wide state, so tests are only isolated when each has its own process, which nextest gives them (see #377). `.config/nextest.toml` kills any test that runs past 30s. Nextest skips doctests, so if you add any, also run `cargo test --workspace --doc`.
5. Rust tests take temporary directories from `scratch_dir` in `meteor_net::testing`, which removes them even when the test panics, and reclaims those of killed tests on the next call. Never add retries: a test that turns out flaky is fixed as a bug.
6. `just e2e [filter]` runs the scripted end-to-end scenarios in `integration_test/`: the real app against a throwaway homeserver in an isolated headless session. Keep a change's verification as a scenario when it fits; see "End-to-end tests" in `README.md`. Scenarios wait on conditions (`MeteorApp.waitFor`), never on sleeps.

## Flutter

1. Newer Flutter versions have switched to a standalone `material_ui` package.
