# Meteor

## Building for iOS / macOS

The Apple Developer Team ID is not committed. Before opening the Xcode project, create a `Local.xcconfig` for each platform from the example file and fill in your own Team ID:

```sh
cp ios/Flutter/Local.xcconfig.example ios/Flutter/Local.xcconfig
cp macos/Runner/Configs/Local.xcconfig.example macos/Runner/Configs/Local.xcconfig
```

`Local.xcconfig` is git-ignored.

## Building the Flatpak

The manifest in `flatpak/` targets the GNOME 51 runtime (freedesktop 26.08). The build needs network access, since Flutter, pub and cargo download their dependencies while building.

Build and install for the current user with [just](https://github.com/casey/just), then run it:

```sh
just flatpak-install
flatpak run cc.lxy.meteor
```

`just flatpak` builds into `flatpak-build` without installing. Without just, run the `flatpak-builder` commands from the `justfile` directly, e.g.:

```sh
flatpak-builder --user --install-deps-from=flathub --force-clean --install flatpak-build flatpak/cc.lxy.meteor.yml
```

To produce a distributable bundle instead, export to a repo and run `flatpak build-bundle`:

```sh
flatpak-builder --user --install-deps-from=flathub --force-clean --repo=flatpak-repo flatpak-build flatpak/cc.lxy.meteor.yml
flatpak build-bundle flatpak-repo meteor.flatpak cc.lxy.meteor
```
