# Meteor

Meteor is a fast, cross-platform client for the [Matrix](https://matrix.org) chat network. It works with any Matrix homeserver that supports sliding sync, and keeps your conversations end-to-end encrypted.

- Direct chats, rooms and spaces, with room discovery, invites and threads
- Messages with replies, reactions, media and voice messages
- Voice and video calls that work with Element Call
- End-to-end encryption with device verification, key backup and recovery
- Several accounts side by side, with password or single sign-on login
- Native on Linux and Android: Flutter for the interface, Rust for the Matrix protocol

> [!NOTE]
> Meteor used to uspport macOS, iOS and Windows, but now it targets Linux and Android only. The macOS, iOS and Windows code has been removed.

## Platforms

| Platform | Minimum version |
| --- | --- |
| Android | 10 |
| Linux | any desktop with Flatpak, or a native build |

## Getting Meteor

Build it from source. You need [Flutter](https://docs.flutter.dev/get-started/install), [Rust](https://rustup.rs) and [just](https://github.com/casey/just); the Rust targets each platform needs are listed in [Building](docs/building.md).

- **Linux**: `just flatpak-deps` once, then `just flatpak-install`, and start it with `flatpak run cc.lxy.meteor`.
- **Android**: `flutter build apk`.

Notifications while the app is closed need a UnifiedPush distributor such as ntfy, see [Push notifications](docs/push.md).

## Privacy

Meteor has no analytics, ads or tracking. The [privacy policy](PRIVACY.md), also in the app under Settings → About, tells what it stores on your device and what it sends where.

## Development

Developer documentation is in [`docs/`](docs/README.md).

## License

Apache License 2.0, see [LICENSE](LICENSE).
