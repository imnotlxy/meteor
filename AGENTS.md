# Meteor Coding Guidelines

## About the Project

Meteor is a Matrix chat client. It utilizes Flutter for performant cross-platform GUI, and Matrix Rust SDK for Matrix standard compliance.

Communication between Dart and Rust goes through a hand-written `dart:ffi` layer: Dart issues commands via `meteor_account_command` (account id + JSON args + optional byte payload, results delivered on a `ReceivePort`), Rust pushes events through the same port (`native/hub/src/ffi/events.rs`), and hot paths like the message timeline are read synchronously via snapshot handles. DTOs are `serde_json` camelCase structs in `native/meteor-dto/src` mirrored by `fromJson` models in `lib/models`. The typed Dart surface is `Hub`/`HubEvents` in `lib/services/native/hub.dart`. These are wired to Matrix SDK flows for authentication (login/logout/session restore, several signed-in accounts with one running at a time and switching between them), room list and sync updates, room discovery and joining, direct chat user search and creation, room creation/invites/members, chat messages (fetch, send, delete, reactions, media, pagination), account info/profile updates, and encryption verification (SAS, key backup, recovery).

The Flutter UI is functional with the following pages: login, room list (adaptive single/two-pane layout), chat room (with message bubbles and compose bar), encryption settings, account settings, room discovery, new direct chat, and new room creation.

## Coding Rules

1. Use `MediaQuery.xxxOf(context)` instead of `MediaQuery.of(context).xxx`.
2. Prefer self-explanatory code over comments. Write comments only to explain "why", not "what". Use meaningful variable and function names instead of comments. Never commit commented-out code.
3. Avoid deeply nested `build()` functions by extracting logical blocks into separate widgets. However, avoid over-fragmenting trivial wrappers (e.g., a single component with some styling) unless they have reuse value or contain significant logic.
4. Avoid time-consuming operations in `build()` functions. Use `FutureBuilder` or `StreamBuilder` for async operations, and `compute()` or isolates for heavy computations.
5. Provide concise introductory comments for public classes and complex components. While internal logic should remain self-explanatory (Rule 2), a high-level summary at the class/file level helps developers quickly establish context and understand the component's role.
6. Always obtain colors from `Theme.of(context).colorScheme` (e.g., `colorScheme.primary`, `colorScheme.surface`). Define custom semantic colors as `ThemeExtension` when the built-in ColorScheme roles are insufficient.
7. Do not hold `tokio::sync::RwLock` read guards across `.await` points. Clone the inner `Arc<Client>` inside a narrow scope, `drop` the guard immediately, and perform all async work with the cloned `Arc`. This prevents blocking writes (login/logout/sync updates) and eliminates deadlock risk.
8. `meteor_init` must only install the Dart port and spawn work onto the tokio runtime; never block it. On Flutter hot restart the Rust runtime survives, so one-time initialization (e.g. `configure_app_data_dir`) must detect the already-initialized state and re-emit current state events instead of failing.
9. The interactive app syncs only via sliding sync: `matrix_sdk_ui::sync_service::SyncService` with offline mode (`native/hub/src/client/session/sync.rs`). Do not add a `/v3/sync` loop; hook post-sync work onto `SyncService` state or `Client::subscribe_to_all_room_updates`, and keep restart delays short and bounded so reconnecting never waits long.

## Tools

1. You don't need to re-write a whole source file if only a small part of it requires being changed.
2. There is no code generation for the FFI layer. When adding a command, add its arg struct and `dispatch` arm in its domain file under `native/hub/src/ffi/commands/`, a typed wrapper in `lib/services/native/hub.dart`, and keep the DTO in `native/meteor-dto/src` and the Dart `fromJson` model in sync. For events, add an emitter in `native/hub/src/ffi/events.rs` and a stream in `HubEvents`.
3. Flutter builds the Rust crates through Dart build hooks (`hook/build.dart` with `packages/meteor_cargo`), not cargokit; see "Building the Rust library" in `README.md` for the required Rust targets and why environment variables for cargo go into the `[env]` table of a Cargo configuration file.
4. Run Rust tests from the repository root with `cargo nextest run --workspace`, and never with plain `cargo test`: hub keeps process-wide state, so tests are only isolated when each has its own process, which nextest gives them (see #377). `.config/nextest.toml` kills any test that runs past 30s. Nextest skips doctests, so if you add any, also run `cargo test --workspace --doc`.
5. Rust tests take temporary directories from `scratch_dir` in `native/hub/src/client/testing`, which removes them even when the test panics, and reclaims those of killed tests on the next call. Never add retries: a test that turns out flaky is fixed as a bug.
6. `just e2e [filter]` runs the scripted end-to-end scenarios in `integration_test/`: the real app against a throwaway homeserver in an isolated headless session. Keep a change's verification as a scenario when it fits; see "End-to-end tests" in `README.md`. Scenarios wait on conditions (`MeteorApp.waitFor`), never on sleeps.

## Flutter

1. Newer Flutter versions have switched to a standalone `material_ui` package.
