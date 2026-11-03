// Takes files dropped on the app's view and attachments from the clipboard,
// and puts copied images on it; see attachment_transfer.h and
// image_clipboard.h. Saving downloads needs no Linux side: the app
// asks where to save through the file chooser portal itself.

#include "include/meteor_files/meteor_files_plugin.h"

#include "attachment_transfer.h"
#include "image_clipboard.h"

void meteor_files_plugin_register_with_registrar(
    FlPluginRegistrar* registrar) {
  // Drops land on the view and the clipboard is the view's display's, so an
  // engine without a view, such as a background one, has nothing to offer.
  FlView* view = fl_plugin_registrar_get_view(registrar);
  if (view == nullptr) {
    return;
  }
  FlBinaryMessenger* messenger = fl_plugin_registrar_get_messenger(registrar);
  attachment_transfer_register(view, messenger);
  image_clipboard_register(view, messenger);
}
