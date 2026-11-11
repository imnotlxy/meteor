# System integration

## Single instance

Two Meteor processes for the same user would share one data directory and crypto store, so a second launch hands its arguments to the running instance and exits:

- **Linux**: the app owns the D-Bus name `cc.lxy.meteor` on the session bus; a second launch forwards its command line over D-Bus. If the bus forbids owning the name, Meteor starts without the guard.
- **macOS**: `open -n` and running `Meteor.app/Contents/MacOS/meteor` directly activate the running instance and exit.
- **Windows**: the first process holds an exclusive lock on `instance.lock` next to the data directory under `%APPDATA%`. A launch in the same logon session forwards its arguments with `WM_COPYDATA`; one in another logon session shows a message box and exits.

Debug and release builds share the data directory, so they exclude each other too. During development, `flutter run` exits right away while another Meteor runs in the same session; quit that one first. To run a second instance on Linux, give it its own data directory and session bus:

```sh
XDG_DATA_HOME=/tmp/meteor-second dbus-run-session -- flutter run -d linux
```

On macOS a second instance needs a different bundle identifier, and on Windows another Windows account.

## Opening Matrix links

Meteor opens `matrix:` links (`matrix:r/room:example.org`, `matrix:u/user:example.org`, ...) from the system, and matrix.to links where the platform routes them to Meteor. The runners pass them to Dart on the `cc.lxy.meteor/system_links` channel.

- **Linux**: the desktop file declares `x-scheme-handler/matrix`. matrix.to is not registered, since `https` links belong to the browser.
- **Android**: `MainActivity` handles `matrix:` links. matrix.to is an unverified link (matrix.to can't list Meteor in its `assetlinks.json`), so it opens in Meteor only if the user adds it under Meteor's "Open by default" settings.
- **iOS and macOS**: `Info.plist` registers the `matrix` URL scheme.
- **Windows**: only the MSIX package registers `matrix:`, in its manifest; the plain executable registers nothing.

## Clipboard on Android

Android's clipboard holds URIs, not image bytes, so "Copy image" writes the image (decrypted, for encrypted rooms) to `cache/meteor_files/copied_images` and puts a content URI of `ClipboardImageProvider` on the clipboard. The provider is not exported; apps read the file only through the grant the clipboard gives them. The clip's description names the file, and every other file there is deleted when Meteor can see what the clipboard holds: after the next copy, when the clipboard changes while Meteor is in front, and when its window gains focus (including app start). The file the clipboard still offers stays, so pasting it later in another app works. The clip is not marked sensitive, so the system shows its preview.

Pasting reads the clip's content URIs while the grant holds and copies them to `cache/meteor_files/pasted/<uuid>`. The composer deletes that folder once the attachment preview is closed; the first paste of a process clears what an earlier process left. Since Flutter's toolbar only offers Paste for text, the composer adds the item when the clip's description (read without the system's "pasted" notice) lists other types. Keyboards that insert images (`commitContent`) reach the composer through `contentInsertionConfiguration`.
