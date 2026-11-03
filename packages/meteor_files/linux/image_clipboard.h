#ifndef METEOR_FILES_IMAGE_CLIPBOARD_H_
#define METEOR_FILES_IMAGE_CLIPBOARD_H_

#include <flutter_linux/flutter_linux.h>
#include <gtk/gtk.h>

// Puts an image Flutter hands over on the view's clipboard, as PNG and, when
// it came in another format, also in that one.
void image_clipboard_register(FlView* view, FlBinaryMessenger* messenger);

#endif  // METEOR_FILES_IMAGE_CLIPBOARD_H_
