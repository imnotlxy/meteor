# Privacy Policy

Last updated: December 1, 2026

Meteor is an open-source client for [Matrix](https://matrix.org), an open network for chat and calls. This policy explains what information Meteor handles, where it goes, and what you can do about it. It applies to the Meteor app on Android, iOS, macOS, Windows and Linux. Meteor is developed by LIU Xinyu and DING Yicui ("we", "us").

## Summary

- Meteor has no accounts or servers of its own for your messages. You sign in to a Matrix homeserver of your choice, and that homeserver stores your account and your conversations.
- Meteor contains no advertising, analytics, tracking or crash reporting, and we do not sell or share your information.
- The only server we run is a push gateway that wakes the app when a message arrives. It receives no message content, no sender and no room name.
- Messages in encrypted rooms are end-to-end encrypted. New direct chats are always encrypted, and new rooms are encrypted by default.
- Your messages, keys and settings stay on your device and on your homeserver. Meteor keeps them out of system backups wherever the system lets it.

## Your homeserver and the Matrix network

When you sign in, Meteor connects to the homeserver you name, and everything you do in Meteor goes through it: your account, profile, contacts, room memberships, messages, files, reactions and calls. The homeserver is run by whoever operates it, for example your organization, a public provider or yourself, not by us. Its operator decides how long it keeps your data and what it does with it, and you should read their privacy policy.

Matrix is federated. When you take part in a room with people on other homeservers, those homeservers receive and store a copy of the room, including the messages you send there, your display name, your avatar and your membership. In encrypted rooms the servers cannot read message content, but they still see who is in a room, who sends a message and when. Messages you delete are removed from view, but servers and other participants may already have a copy.

Besides your messages, Meteor sends your homeserver the following:

- **Sign-in information.** Your user ID and password, or a sign-in through your browser with the homeserver's single sign-on or account provider. Meteor names each new session "Meteor" followed by your operating system, for example "Meteor (Android)", and you can rename it. Every request carries the app name and version. Your homeserver also sees your IP address, as any server you connect to does.
- **Read receipts, typing notifications and online status.** These show other people when you have read their messages, when you are typing, and whether you are online. All three are on by default and can be turned off under Settings → Privacy. With read receipts off, Meteor still sends private receipts that only your own sessions see, so your unread counts stay in sync.
- **Encryption keys.** Your devices' public keys and cross-signing keys, so others can encrypt for you and verify you. If you turn on key backup, the keys to your messages are stored on the homeserver, encrypted with a recovery key that only you hold.
- **Account settings.** Lists such as your ignored users, direct chats, favorite rooms, recent emoji, custom emoji and when to show media previews are stored on your homeserver, so that your other sessions see them.
- **Searches.** Searches in the user directory and the room directory, and by default searches in unencrypted rooms. Messages in encrypted rooms are always searched on your device. You can have Meteor search unencrypted rooms on your device too, by turning off "Search messages on the server" in Settings.
- **Link previews.** To show a preview of a website linked in a message, Meteor asks your homeserver to fetch the page, so the website sees your homeserver rather than you. Link previews are on by default in unencrypted rooms and off by default in encrypted rooms, since asking for a preview tells your homeserver the link. You can change both under Settings → Privacy.
- **Reports.** If you report a message or a room, the report and the reason you give go to your homeserver's administrators.

### Files and photos

Before sending a photo, Meteor removes its metadata, such as the location where it was taken and the camera model, and scales it down. Before sending a video in the MP4 or QuickTime format, Meteor removes its metadata too, such as the location where it was recorded, the device and when it was made; the video itself is not changed. What some cameras, such as action cameras, record along with the picture and sound, such as their position second by second, stays in the video. If you turn on "Send original", or the metadata of a photo or video cannot be removed and you choose to send it anyway, it is sent as it is, metadata included. A video shared to Meteor from another app whose metadata cannot be removed is sent as it is, as there is nobody to ask. Other files are sent as they are, along with their file names, so remove any metadata you do not want to share before sending them. In encrypted rooms, files are encrypted before they are uploaded.

## Push notifications

To notify you when the app is not running, the builds of Meteor we publish for Android, iOS and macOS use Firebase Cloud Messaging (FCM), a service of Google. Meteor for Windows and Linux does not use FCM, and neither do builds made from the source code unless whoever builds them turns it on; these show notifications only while Meteor is running. You can turn off push notifications in Settings, and notifications then appear only while Meteor is open.

With push notifications on:

- Meteor gets a push token from FCM and registers it with your homeserver, together with the address of our push gateway, the name of your session, your language and a random identifier of the account on your device.
- When a message arrives, your homeserver sends our push gateway the push token, the room ID, the message ID and your unread count, together with what Meteor registered with the token: the app's ID, your kind of device (Android or Apple) and the random identifier of the account on your device. It never sends the content of the message, its sender or the room name. The gateway passes this on to FCM, so Google receives it too, and FCM delivers it to your device, on iOS and macOS through Apple Push Notification service.
- Meteor then fetches the message from your homeserver and decrypts it on your device to show the notification.

Our push gateway uses this information only to deliver notifications. It keeps logs of the pushes it handles, which contain this information, to run the service and fix problems with it, and deletes them once they are no longer needed for that. Google's handling of FCM data is described in the [Firebase privacy information](https://firebase.google.com/support/privacy). Meteor uses no Firebase product other than Cloud Messaging, and turns off Firebase's analytics collection.

Notifications show the room name, the sender in group chats, and the beginning of the message. Use your system's notification settings to hide them on the lock screen. On Linux, Meteor hands each notification to the desktop's notification service with its title, its text and the picture of the room or sender, also when its helper shows a pushed message while Meteor is not running; the picture is one Meteor keeps on the device already. On iOS, Meteor tells the system who sent a message, so that it can show the sender's picture with the notification; this stays on your device.

To show a room's picture with a notification, Meteor fetches a small copy of it from your homeserver when it shows the notification, whether a push or the running app brought the message, and keeps it on your device for the next one. With notifications turned off in Settings it fetches none. See [On your device](#on-your-device) for how long these pictures are kept.

## Calls

Voice and video calls use the call service (a LiveKit server) that your homeserver names, run by your homeserver's operator or someone they chose. Meteor asks your homeserver, or a token service it names, for permission to join, and then sends your audio, video and screen to the call service. In encrypted rooms, call media is end-to-end encrypted, so the call service cannot see or hear it. In unencrypted rooms it is not. The call service sees your IP address and when you join and leave.

On Android, calls appear in the system's call controls.

## On your device

Meteor stores the following on your device, in the app's private storage:

- your sign-in tokens for each account
- your encryption keys
- your rooms and message history, including messages of encrypted rooms in decrypted form, and a search index of them
- drafts, a log of your calls, and caches of images and other media you viewed
- small pictures of the rooms that notifications were shown for, at most the 200 used last; they are shared by the accounts on the device
- your settings and, if you use one, your app lock PIN, of which only a salted hash is stored

These files are protected by your device's operating system, not encrypted by Meteor. Anyone who can unlock your device and read the app's files can read them. The app lock hides the app but does not encrypt anything. To protect your data, use the screen lock and disk encryption of your device.

Meteor keeps these files out of system backups, cloud backups and device transfers, because a copy could act as your session elsewhere. On Linux it cannot do so: if you back up your home folder, exclude Meteor's data folder from it (with Flatpak, `~/.var/app/cc.lxy.meteor`), or keep the backup as safe as the device. After a restore or a move to a new device, sign in again and recover your messages with your recovery key or another session.

Meteor writes no log files and has no feature that sends logs or diagnostics anywhere.

Some things are done entirely on your device: scanning QR codes, and transcribing voice messages on iOS and macOS, which Meteor does only with the system's on-device speech recognition so that the audio never leaves the device.

## Permissions

Meteor asks for permissions only when you use the feature that needs them:

- **Microphone:** voice messages, calls, and the sound of videos you record.
- **Camera:** taking photos and videos, scanning QR codes to sign in or verify a session, and video calls.
- **Photos:** choosing photos and videos to send, and saving them.
- **Notifications:** showing new messages and incoming calls.
- **Speech recognition** (iOS and macOS): transcribing voice messages on your device.
- **Face ID, Touch ID or fingerprint:** unlocking the app lock.
- **Calls** (Android): showing Meteor calls in the system's call controls and keeping them running.
- **Screen recording:** sharing your screen in a call.

Meteor does not access your location, your contacts or your phone's call history. It reads the clipboard only when you paste.

## Sharing to Meteor

When you share something from another app to Meteor, Meteor copies it into temporary storage, sends it to the chat you pick, and then deletes the copy. On iOS and macOS, the share extension uses your stored session to list your chats and send.

## Links and other websites

Links in messages and in this policy open in your browser, and signing in with single sign-on or an account provider happens on your provider's website. Those websites have their own privacy policies.

## Deleting your data

- **Signing out** ends the session on your homeserver and deletes that account's data from your device, including its messages, keys, search index and cached media. The pictures kept for notifications are deleted for every account when you sign out of one, and fetched again for the others when they next show a notification. If you had not set up key backup or another session, you lose access to the history of your encrypted messages. Files you saved elsewhere on your device are kept, and so are the app's settings and app lock, which belong to the device.
- If your homeserver ends a session of an account you are not using at the moment, Meteor keeps its data until you sign in again or remove the account.
- **Uninstalling** Meteor deletes everything it stored on Android, iOS and Windows. On macOS and Linux its data folder can remain after the app is removed, so sign out of every account first. With Flatpak, uninstall with `flatpak uninstall --delete-data cc.lxy.meteor`.
- **Deactivating your account** under Settings → Account permanently disables your account on your homeserver. What happens to your messages there is up to your homeserver and the other servers in your rooms. Accounts that sign in through an account provider are deactivated on the provider's website.
- To have data removed from your homeserver, contact its operator.

## Children

Meteor is not directed at children under 13, and we do not knowingly collect information from them. Whether children may use a homeserver is up to its operator.

## Changes to this policy

When Meteor starts handling information differently, we update this policy and the date at its top. The policy in the app always matches the version you have, and its history is in Meteor's source repository.

## Contact

Meteor is open source, so you can check everything this policy says in its source code at [github.com/imnotlxy/meteor](https://github.com/imnotlxy/meteor). For questions about this policy or Meteor's push gateway, open an issue there. For questions about your account or the data on your homeserver, contact your homeserver's operator.
