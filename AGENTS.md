# Meteor Coding Guidelines

## About the Project

Meteor is a Matrix chat client. It utilizes Flutter for performant cross-platform GUI, and Matrix Rust SDK for Matrix standard compliance. Currently the project is in a very early stage. We are building a UI prototype.

Communication between Dart and Rust is supported by `rinf`. For now, protocols for FFI communication haven't been implemented. Work will start after the UI prototype is ready.

## Coding Rules

1. Use `MediaQuery.xxxOf(context)` instead of `MediaQuery.of(context).xxx`.
2. Prefer self-explanatory code over comments. Write comments only to explain "why", not "what". Use meaningful variable and function names instead of comments. Never commit commented-out code.
3. Avoid deeply nested `build()` functions by extracting logical blocks into separate widgets. However, avoid over-fragmenting trivial wrappers (e.g., a single component with some styling) unless they have reuse value or contain significant logic.
4. Avoid time-consuming operations in `build()` functions. Use `FutureBuilder` or `StreamBuilder` for async operations, and `compute()` or isolates for heavy computations.
5. Provide concise introductory comments for public classes and complex components. While internal logic should remain self-explanatory (Rule 2), a high-level summary at the class/file level helps developers quickly establish context and understand the component's role.

## Tool Calls

1. You don't need to re-write a whole source file if only a small part of it requires being changed.
