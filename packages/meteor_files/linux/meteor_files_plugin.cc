// Takes files dropped on the app's view and attachments from the clipboard;
// see attachment_transfer.h. Saving downloads needs no Linux side: the app
// asks where to save through the file chooser portal itself.

#include "include/meteor_files/meteor_files_plugin.h"

#include "attachment_transfer.h"

void meteor_files_plugin_register_with_registrar(
    FlPluginRegistrar* registrar) {
  // Drops land on the view and the clipboard is the view's display's, so an
  // engine without a view, such as a background one, has nothing to offer.
  FlView* view = fl_plugin_registrar_get_view(registrar);
  if (view == nullptr) {
    return;
  }
  attachment_transfer_register(view,
                               fl_plugin_registrar_get_messenger(registrar));
}
