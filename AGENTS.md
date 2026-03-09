# Meteor Coding Guidelines

## About the Project
Meteor is a Matrix chat client. It utilizes Flutter for performant cross-platform GUI, and Matrix Rust SDK for Matrix standard compliance. Currently the project is in a very early stage. We are building a UI prototype.

Communication between Dart and Rust is supported by `rinf`. For now, protocols for FFI communication haven't been implemented. Work will start after the UI prototype is ready. 

## Coding Rules
1. Use `MediaQuery.xxxOf(context)` instead of `MediaQuery.of(context).xxx`.
2. Prefer self-explanatory code over comments. Write comments only to explain "why", not "what". Use meaningful variable and function names instead of comments. Never commit commented-out code.
3. Avoid deeply nested `build()` functions in Dart code by extracting nested widgets into separate `StatelessWidget` classes.
4. Avoid time-consuming operations in `build()` functions. Use `FutureBuilder` or `StreamBuilder` for async operations, and `compute()` or isolates for heavy computations.