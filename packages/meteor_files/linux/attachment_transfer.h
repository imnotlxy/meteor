#ifndef METEOR_FILES_ATTACHMENT_TRANSFER_H_
#define METEOR_FILES_ATTACHMENT_TRANSFER_H_

#include <flutter_linux/flutter_linux.h>
#include <gtk/gtk.h>

// Accepts files dropped on the Flutter view and reads attachments from the
// clipboard for Flutter. Files handed over through the XDG FileTransfer
// portal are resolved to document portal paths, which stay readable inside a
// Flatpak sandbox; a `text/uri-list` is passed along as a fallback.
void attachment_transfer_register(FlView* view, FlBinaryMessenger* messenger);

#endif  // METEOR_FILES_ATTACHMENT_TRANSFER_H_
