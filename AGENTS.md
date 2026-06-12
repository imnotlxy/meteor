# Meteor Coding Guidelines

## About the Project

Meteor is a Matrix chat client. It utilizes Flutter for performant cross-platform GUI, and Matrix Rust SDK for Matrix standard compliance.

Communication between Dart and Rust is supported by `rinf`. FFI signal protocols have been implemented and wired to Matrix SDK flows for authentication (login/logout/session restore), room list and sync updates, room discovery and joining, direct chat user search and creation, room creation/invites/members, chat messages (fetch, send, delete, reactions, media, pagination), account info/profile updates, and encryption verification (SAS, key backup, recovery).

The Flutter UI is functional with the following pages: login, room list (adaptive single/two-pane layout), chat room (with message bubbles and compose bar), encryption settings, account settings, room discovery, new direct chat, and new room creation.

## Coding Rules

1. Use `MediaQuery.xxxOf(context)` instead of `MediaQuery.of(context).xxx`.
2. Prefer self-explanatory code over comments. Write comments only to explain "why", not "what". Use meaningful variable and function names instead of comments. Never commit commented-out code.
3. Avoid deeply nested `build()` functions by extracting logical blocks into separate widgets. However, avoid over-fragmenting trivial wrappers (e.g., a single component with some styling) unless they have reuse value or contain significant logic.
4. Avoid time-consuming operations in `build()` functions. Use `FutureBuilder` or `StreamBuilder` for async operations, and `compute()` or isolates for heavy computations.
5. Provide concise introductory comments for public classes and complex components. While internal logic should remain self-explanatory (Rule 2), a high-level summary at the class/file level helps developers quickly establish context and understand the component's role.
6. Always obtain colors from `Theme.of(context).colorScheme` (e.g., `colorScheme.primary`, `colorScheme.surface`). Define custom semantic colors as `ThemeExtension` when the built-in ColorScheme roles are insufficient.
7. Do not hold `tokio::sync::RwLock` read guards across `.await` points. Clone the inner `Arc<Client>` inside a narrow scope, `drop` the guard immediately, and perform all async work with the cloned `Arc`. This prevents blocking writes (login/logout/sync updates) and eliminates deadlock risk.
8. In `main()`, spawn all rinf signal handlers before any blocking async initialization (e.g., `try_restore_session`). If initialization blocks `main()`, Dart signals sent before handlers are registered will be lost.
9. The Matrix sync loop must use exponential backoff on failure. Use `SyncSettings::token()` to pass the previous `next_batch` token explicitly between `sync_once` calls, avoiding repeated full initial syncs.
10. When a `rustSignalStream` is listened from multiple widgets, ensure only one listener is responsible for navigation. Other listeners should ignore success events that trigger navigation, to avoid `setState` or `SnackBar` calls after a widget has been disposed.

## Tools

1. You don't need to re-write a whole source file if only a small part of it requires being changed.
2. When looking up Rust crate documentation, always use the `crate-doc` CLI tool. See `crate-doc --help` for usage. If the tool is not available, ask the user to run `cargo install crate-doc-cli`. Note that `crate-doc prepare` may take quite a few minutes so you should allow a longer timeout. Never bypass the tool and read the cargo directory manually.
3. `rinf gen` is quick. When adding, removing, or changing rinf signal structs, or when Dart bindings in `lib/src/bindings` appear missing or stale, run `rinf gen` from the project root before checking diagnostics or building.
