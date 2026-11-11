# Test camera on macOS

`tool/testcamera` is a virtual camera for Macs without one: a CoreMediaIO camera extension named **Meteor Test Camera** and a host app whose command line chooses what it shows. It is only for testing and never ships with Meteor.

## Building and installing

The system only activates a camera extension whose host app is in `/Applications`, and only after the user approves it. Neither needs SIP turned off or `systemextensionsctl developer`. An Apple Development certificate and the Mac Team Provisioning Profile that automatic signing creates are enough; the profile has to include the Mac, and the App ID `cc.lxy.meteor.testcamera` the System Extension capability, which automatic signing registers. Notarization and Developer ID are only needed to hand the app to other Macs.

```sh
DEVELOPMENT_TEAM=<team id> tool/testcamera/build.sh --install
```

Without an Xcode account, sign through an App Store Connect API key by also setting `ASC_KEY_PATH`, `ASC_KEY_ID` and `ASC_ISSUER_ID`. Each build gets a new bundle version, as the system only replaces an activated extension with a different version. The build goes to `tool/testcamera/build`, or `TESTCAMERA_BUILD_DIR`.

`--install` copies the app into `/Applications/MeteorTestCamera.app` and runs `MeteorTestCamera install`. An account that is not an administrator needs an administrator to create that directory for it once:

```sh
sudo mkdir /Applications/MeteorTestCamera.app
sudo chown <user>:staff /Applications/MeteorTestCamera.app
```

The first installation ends with exit status 75 and waits for approval: in System Settings > General > Login Items & Extensions > Camera Extensions, turn on Meteor Test Camera. `systemextensionsctl list` shows the extension as `[activated waiting for user]` until then and `[activated enabled]` after. Installing a newer build replaces the running extension without asking again; the old one stays listed as `[terminated waiting to uninstall on reboot]` until the next restart.

## Controlling it

All commands are run as `/Applications/MeteorTestCamera.app/Contents/MacOS/MeteorTestCamera`:

| Command | Effect |
| --- | --- |
| `show --image code.png` | Shows the image (any format ImageIO reads) fitted on white. |
| `show --pattern` | Back to the built-in checkerboard. |
| `show --size 720x1280` | Frame size; height above width is portrait. |
| `show --animate` / `--still` | A block runs along a strip at the bottom of every frame, or the picture stays still. |
| `disconnect` / `connect` | The camera disappears from the system, or comes back. |
| `status` | Prints the state as JSON and the test camera's device IDs. |
| `state` | Prints only the state. |
| `wait --streaming` / `--idle` | Waits until frames go out to an app, or until none capture. |
| `capture --report FILE` | Captures from the camera and keeps writing to `FILE` what it gets; see below. |

Options of `show` combine, and those left out keep their value. A command the extension refuses, such as an image it cannot decode, fails with the reason and changes nothing; if the camera was already gone from the system when adding it back failed, the state shows it disconnected. When a command returns, the extension has applied it and the system's device list already shows the camera as it left it. With `--wait-frame`, `show` and `connect` also wait until a frame with the new picture went out to an app that is capturing. `--timeout` (30 seconds) only turns a hang into an error. `--id` names the command, so that a script finds its result in `state`.

The extension keeps the result of the last 64 commands, so each command learns its own outcome while others come in. When another command changed the camera before this one took effect, such as a resize before the device list showed this one's size, or a new picture before a frame carried this one's, the command fails with exit status 3 and names the other command.

The device ID follows the frame size. A new size therefore looks like another camera being plugged in, and `connect` at the same size brings back the same camera.

The extension starts connected, at 1280x720, with the animated pattern. It keeps no state: when the system restarts it, it starts over.

The camera and its controls are shared by the whole Mac: every local process can read the state and send commands, whoever installed the camera, and the extension does not check who does. So whoever controls it on one Mac has to trust the others there, and tests that use the camera run one at a time, never in parallel.

## Checks

`tool/testcamera/checks/run.sh` builds and runs the checks that need neither the installed camera nor a camera permission: how the extension handles commands, capturing apps and failing to add or remove its device, how the command line reads a command's progress, and that rendered frames decode as the QR code they show, at every orientation.

`tool/testcamera/acceptance.sh` checks the installed camera: commands sent at once, two apps capturing and one of them stopping, pictures replaced before a frame carried them, and a resize while an app captures. It captures through `MeteorTestCamera capture`, started with `open` so that the camera permission is the test camera's own: the first run asks for it on the desktop. With `--reinstall` it also uninstalls the extension and installs it again, which needs an administrator to confirm on the desktop, and approving it again in System Settings if asked. It waits for conditions with a deadline, never for fixed times, and leaves the camera connected with the animated pattern at 1280x720.

## Uninstalling

```sh
/Applications/MeteorTestCamera.app/Contents/MacOS/MeteorTestCamera uninstall
```

The system asks for an administrator's name and password, so run it from a Terminal on the desktop; over ssh it fails. Then delete the app from `/Applications`.
