/// Hands files between the app and the system: saving a downloaded file
/// where the user picks on Android and iOS, files dropped on the window on
/// Linux, and files or images pasted from the clipboard or copied to it on
/// Linux, macOS, Windows, Android and iOS. It also opens sign-in pages in the
/// system's browser session on Android and iOS.
library;

export 'src/attachment_transfer.dart';
export 'src/browser_sign_in.dart';
export 'src/file_exporter.dart';
export 'src/image_clipboard.dart';
