#include "attachment_transfer.h"

#include <cstring>

namespace {

constexpr char kChannelName[] = "cc.lxy.meteor/attachment_transfer";
constexpr char kPortalFileTransfer[] = "application/vnd.portal.filetransfer";
// The name the FileTransfer target had before xdg-desktop-portal 1.8.
constexpr char kPortalFiles[] = "application/vnd.portal.files";
constexpr const char* kPortalTypes[] = {kPortalFileTransfer, kPortalFiles};
constexpr char kUriList[] = "text/uri-list";
// Sent as they are; anything else GTK can decode is re-encoded as PNG.
constexpr const char* kImageTypes[] = {"image/png", "image/jpeg", "image/gif",
                                       "image/webp", "image/bmp"};
constexpr gint kPortalTimeoutMs = 10000;

struct Transfer {
  FlMethodChannel* channel;
  GtkWidget* widget;
  // Cancelled when the view goes, which ends the clipboard reads under way.
  GCancellable* cancellable;
  // The drop whose data is being collected, if any.
  GdkDragContext* drop_context;
  guint drop_time;
  gint drop_x;
  gint drop_y;
  GList* drop_targets;
  gchar* drop_portal_key;
  gchar* drop_uri_list;
};

// Files collected from a drop or the clipboard, while the portal key, if
// any, is resolved.
struct FileOffer {
  gchar* portal_key;
  gchar* uri_list;
  void (*done)(FileOffer* offer, FlValue* result);
  gpointer user_data;
};

// A portal key is the payload's text up to the first NUL.
gchar* selection_text(GtkSelectionData* data) {
  const gint length = gtk_selection_data_get_length(data);
  if (length <= 0) {
    return nullptr;
  }
  gchar* text = g_strndup(
      reinterpret_cast<const gchar*>(gtk_selection_data_get_data(data)),
      length);
  g_strstrip(text);
  if (*text == '\0') {
    g_free(text);
    return nullptr;
  }
  return text;
}

FlValue* file_result(FileOffer* offer, gchar** portal_paths,
                     const gchar* portal_error) {
  FlValue* result = fl_value_new_map();
  fl_value_set_string_take(result, "kind", fl_value_new_string("files"));
  if (portal_paths != nullptr) {
    FlValue* paths = fl_value_new_list();
    for (gchar** path = portal_paths; *path != nullptr; path++) {
      fl_value_append_take(paths, fl_value_new_string(*path));
    }
    fl_value_set_string_take(result, "portalPaths", paths);
  }
  if (portal_error != nullptr) {
    fl_value_set_string_take(result, "portalError",
                             fl_value_new_string(portal_error));
  }
  if (offer->uri_list != nullptr) {
    fl_value_set_string_take(result, "uriList",
                             fl_value_new_string(offer->uri_list));
  }
  return result;
}

void finish_offer(FileOffer* offer, gchar** portal_paths,
                  const gchar* portal_error) {
  g_autoptr(FlValue) result = file_result(offer, portal_paths, portal_error);
  offer->done(offer, result);
  g_free(offer->portal_key);
  g_free(offer->uri_list);
  g_free(offer);
}

// Typed D-Bus errors only: a missing service or interface means there is no
// usable portal; anything else is the portal refusing this key.
const gchar* portal_error_kind(const GError* error) {
  if (g_error_matches(error, G_DBUS_ERROR, G_DBUS_ERROR_SERVICE_UNKNOWN) ||
      g_error_matches(error, G_DBUS_ERROR, G_DBUS_ERROR_NAME_HAS_NO_OWNER) ||
      g_error_matches(error, G_DBUS_ERROR, G_DBUS_ERROR_UNKNOWN_METHOD) ||
      g_error_matches(error, G_DBUS_ERROR, G_DBUS_ERROR_UNKNOWN_INTERFACE) ||
      g_error_matches(error, G_DBUS_ERROR, G_DBUS_ERROR_UNKNOWN_OBJECT)) {
    return "unavailable";
  }
  return "failed";
}

void portal_files_retrieved(GObject* source, GAsyncResult* result,
                            gpointer user_data) {
  auto* offer = static_cast<FileOffer*>(user_data);
  g_autoptr(GError) error = nullptr;
  g_autoptr(GVariant) reply = g_dbus_connection_call_finish(
      G_DBUS_CONNECTION(source), result, &error);
  if (reply == nullptr) {
    g_warning("FileTransfer.RetrieveFiles failed: %s", error->message);
    finish_offer(offer, nullptr, portal_error_kind(error));
    return;
  }
  g_auto(GStrv) paths = nullptr;
  g_variant_get(reply, "(^as)", &paths);
  finish_offer(offer, paths, nullptr);
}

void portal_bus_ready(GObject*, GAsyncResult* result, gpointer user_data) {
  auto* offer = static_cast<FileOffer*>(user_data);
  g_autoptr(GError) error = nullptr;
  g_autoptr(GDBusConnection) bus = g_bus_get_finish(result, &error);
  if (bus == nullptr) {
    g_warning("No session bus for the FileTransfer portal: %s",
              error->message);
    finish_offer(offer, nullptr, "unavailable");
    return;
  }
  GVariantBuilder options;
  g_variant_builder_init(&options, G_VARIANT_TYPE_VARDICT);
  g_dbus_connection_call(
      bus, "org.freedesktop.portal.Documents",
      "/org/freedesktop/portal/documents",
      "org.freedesktop.portal.FileTransfer", "RetrieveFiles",
      g_variant_new("(sa{sv})", offer->portal_key, &options),
      G_VARIANT_TYPE("(as)"), G_DBUS_CALL_FLAGS_NONE, kPortalTimeoutMs,
      nullptr, portal_files_retrieved, offer);
}

// Takes ownership of [portal_key] and [uri_list].
void resolve_offer(gchar* portal_key, gchar* uri_list,
                   void (*done)(FileOffer*, FlValue*), gpointer user_data) {
  auto* offer = g_new0(FileOffer, 1);
  offer->portal_key = portal_key;
  offer->uri_list = uri_list;
  offer->done = done;
  offer->user_data = user_data;
  if (portal_key == nullptr) {
    finish_offer(offer, nullptr, nullptr);
    return;
  }
  g_bus_get(G_BUS_TYPE_SESSION, nullptr, portal_bus_ready, offer);
}

GdkAtom portal_target(GList* targets) {
  for (const char* name : kPortalTypes) {
    GdkAtom atom = gdk_atom_intern_static_string(name);
    if (g_list_find(targets, atom) != nullptr) {
      return atom;
    }
  }
  return GDK_NONE;
}

gboolean offers_files(GdkDragContext* context) {
  GList* targets = gdk_drag_context_list_targets(context);
  return portal_target(targets) != GDK_NONE ||
         g_list_find(targets, gdk_atom_intern_static_string(kUriList)) !=
             nullptr;
}

void send_event(Transfer* transfer, const gchar* method, FlValue* args) {
  fl_method_channel_invoke_method(transfer->channel, method, args, nullptr,
                                  nullptr, nullptr);
}

FlValue* position_args(gint x, gint y) {
  FlValue* args = fl_value_new_map();
  fl_value_set_string_take(args, "x", fl_value_new_float(x));
  fl_value_set_string_take(args, "y", fl_value_new_float(y));
  return args;
}

void clear_drop(Transfer* transfer) {
  g_clear_object(&transfer->drop_context);
  g_clear_pointer(&transfer->drop_targets, g_list_free);
  g_clear_pointer(&transfer->drop_portal_key, g_free);
  g_clear_pointer(&transfer->drop_uri_list, g_free);
}

struct DropDelivery {
  Transfer* transfer;
  GdkDragContext* context;
  guint time;
  gint x;
  gint y;
};

void drop_resolved(FileOffer* offer, FlValue* result) {
  auto* delivery = static_cast<DropDelivery*>(offer->user_data);
  fl_value_set_string_take(result, "x", fl_value_new_float(delivery->x));
  fl_value_set_string_take(result, "y", fl_value_new_float(delivery->y));
  send_event(delivery->transfer, "drop", result);
  // Finished only now: the source keeps a portal transfer alive until then.
  gtk_drag_finish(delivery->context, TRUE, FALSE, delivery->time);
  g_object_unref(delivery->context);
  g_free(delivery);
}

void request_next_drop_target(Transfer* transfer) {
  if (transfer->drop_targets != nullptr) {
    auto target = static_cast<GdkAtom>(transfer->drop_targets->data);
    transfer->drop_targets =
        g_list_delete_link(transfer->drop_targets, transfer->drop_targets);
    gtk_drag_get_data(transfer->widget, transfer->drop_context, target,
                      transfer->drop_time);
    return;
  }
  auto* delivery = g_new0(DropDelivery, 1);
  delivery->transfer = transfer;
  delivery->context = GDK_DRAG_CONTEXT(g_object_ref(transfer->drop_context));
  delivery->time = transfer->drop_time;
  delivery->x = transfer->drop_x;
  delivery->y = transfer->drop_y;
  gchar* portal_key = g_steal_pointer(&transfer->drop_portal_key);
  gchar* uri_list = g_steal_pointer(&transfer->drop_uri_list);
  clear_drop(transfer);
  resolve_offer(portal_key, uri_list, drop_resolved, delivery);
}

gboolean drag_motion_cb(GtkWidget*, GdkDragContext* context, gint x, gint y,
                        guint time, gpointer user_data) {
  auto* transfer = static_cast<Transfer*>(user_data);
  if (!offers_files(context)) {
    gdk_drag_status(context, static_cast<GdkDragAction>(0), time);
    return FALSE;
  }
  gdk_drag_status(context, GDK_ACTION_COPY, time);
  g_autoptr(FlValue) args = position_args(x, y);
  send_event(transfer, "dragOver", args);
  return TRUE;
}

void drag_leave_cb(GtkWidget*, GdkDragContext*, guint, gpointer user_data) {
  auto* transfer = static_cast<Transfer*>(user_data);
  send_event(transfer, "dragLeave", nullptr);
}

gboolean drag_drop_cb(GtkWidget*, GdkDragContext* context, gint x, gint y,
                      guint time, gpointer user_data) {
  auto* transfer = static_cast<Transfer*>(user_data);
  if (!offers_files(context)) {
    return FALSE;
  }
  if (transfer->drop_context != nullptr) {
    gtk_drag_finish(transfer->drop_context, FALSE, FALSE, transfer->drop_time);
    clear_drop(transfer);
  }
  transfer->drop_context = GDK_DRAG_CONTEXT(g_object_ref(context));
  transfer->drop_time = time;
  transfer->drop_x = x;
  transfer->drop_y = y;
  GList* targets = gdk_drag_context_list_targets(context);
  // The portal key first: the uri-list names host paths a sandbox may not
  // be able to open, so it only serves as a fallback.
  GdkAtom portal = portal_target(targets);
  if (portal != GDK_NONE) {
    transfer->drop_targets = g_list_append(transfer->drop_targets, portal);
  }
  GdkAtom uri_list = gdk_atom_intern_static_string(kUriList);
  if (g_list_find(targets, uri_list) != nullptr) {
    transfer->drop_targets = g_list_append(transfer->drop_targets, uri_list);
  }
  request_next_drop_target(transfer);
  return TRUE;
}

void drag_data_received_cb(GtkWidget*, GdkDragContext* context, gint, gint,
                           GtkSelectionData* data, guint, guint,
                           gpointer user_data) {
  auto* transfer = static_cast<Transfer*>(user_data);
  if (context != transfer->drop_context) {
    return;
  }
  GdkAtom target = gtk_selection_data_get_target(data);
  if (target == gdk_atom_intern_static_string(kUriList)) {
    g_free(transfer->drop_uri_list);
    transfer->drop_uri_list = selection_text(data);
  } else {
    g_free(transfer->drop_portal_key);
    transfer->drop_portal_key = selection_text(data);
  }
  request_next_drop_target(transfer);
}

// One clipboard read, answered once everything it needs has arrived. It
// never touches the view, and once the view is gone it is dropped unanswered.
struct ClipboardRead {
  FlMethodCall* method_call;
  GtkClipboard* clipboard;
  GCancellable* cancellable;
  gboolean wants_uri_list;
  gchar* portal_key;
  // The image targets still to try, best first.
  GList* image_targets;
  // Why the last image target tried could not be used.
  const gchar* image_error;
};

void free_read(ClipboardRead* read) {
  g_object_unref(read->method_call);
  g_object_unref(read->cancellable);
  g_free(read->portal_key);
  g_list_free(read->image_targets);
  g_free(read);
}

void respond(ClipboardRead* read, FlValue* result) {
  if (!g_cancellable_is_cancelled(read->cancellable)) {
    fl_method_call_respond_success(read->method_call, result, nullptr);
  }
  free_read(read);
}

void clipboard_files_resolved(FileOffer* offer, FlValue* result) {
  respond(static_cast<ClipboardRead*>(offer->user_data), result);
}

void clipboard_uri_list_received(GtkClipboard*, GtkSelectionData* data,
                                 gpointer user_data) {
  auto* read = static_cast<ClipboardRead*>(user_data);
  gchar* uri_list = data == nullptr ? nullptr : selection_text(data);
  if (read->portal_key == nullptr && uri_list == nullptr) {
    respond(read, nullptr);
    return;
  }
  resolve_offer(g_steal_pointer(&read->portal_key), uri_list,
                clipboard_files_resolved, read);
}

void clipboard_portal_key_received(GtkClipboard* clipboard,
                                   GtkSelectionData* data,
                                   gpointer user_data) {
  auto* read = static_cast<ClipboardRead*>(user_data);
  read->portal_key = data == nullptr ? nullptr : selection_text(data);
  if (read->wants_uri_list) {
    gtk_clipboard_request_contents(clipboard,
                                   gdk_atom_intern_static_string(kUriList),
                                   clipboard_uri_list_received, read);
    return;
  }
  clipboard_uri_list_received(clipboard, nullptr, read);
}

gboolean is_sent_as_is(const gchar* mime_type) {
  for (const char* name : kImageTypes) {
    if (g_strcmp0(name, mime_type) == 0) {
      return TRUE;
    }
  }
  return FALSE;
}

// Image data checked, and converted to PNG if needed, off the main thread.
struct ImageJob {
  GBytes* bytes;
  gchar* mime_type;
};

struct ImageResult {
  GBytes* bytes;
  gchar* mime_type;
  // Set instead of the image when it cannot be used.
  const gchar* error;
};

void free_image_job(gpointer data) {
  auto* job = static_cast<ImageJob*>(data);
  g_bytes_unref(job->bytes);
  g_free(job->mime_type);
  g_free(job);
}

void free_image_result(gpointer data) {
  auto* result = static_cast<ImageResult*>(data);
  g_clear_pointer(&result->bytes, g_bytes_unref);
  g_free(result->mime_type);
  g_free(result);
}

// Decodes the whole image, so a truncated or corrupt one is caught here
// rather than after it was sent.
ImageResult* convert_image(const ImageJob* job) {
  auto* result = g_new0(ImageResult, 1);
  const gboolean sent_as_is = is_sent_as_is(job->mime_type);
  g_autoptr(GError) error = nullptr;
  g_autoptr(GdkPixbufLoader) loader =
      gdk_pixbuf_loader_new_with_mime_type(job->mime_type, &error);
  if (loader == nullptr) {
    // Without a loader for it, a format that is sent as it is goes
    // unchecked; the receiving clients decode it themselves.
    if (sent_as_is) {
      result->bytes = g_bytes_ref(job->bytes);
      result->mime_type = g_strdup(job->mime_type);
    } else {
      result->error = "undecodable";
    }
    return result;
  }
  gsize length = 0;
  const auto* data =
      static_cast<const guchar*>(g_bytes_get_data(job->bytes, &length));
  const gboolean written =
      gdk_pixbuf_loader_write(loader, data, length, &error);
  // Closed even after a failed write, which a loader insists on.
  const gboolean closed =
      gdk_pixbuf_loader_close(loader, written ? &error : nullptr);
  GdkPixbuf* pixbuf = gdk_pixbuf_loader_get_pixbuf(loader);
  if (!written || !closed || pixbuf == nullptr) {
    result->error = "undecodable";
    return result;
  }
  if (sent_as_is) {
    result->bytes = g_bytes_ref(job->bytes);
    result->mime_type = g_strdup(job->mime_type);
    return result;
  }
  gchar* buffer = nullptr;
  gsize buffer_length = 0;
  if (!gdk_pixbuf_save_to_buffer(pixbuf, &buffer, &buffer_length, "png",
                                 &error, nullptr)) {
    result->error = "unencodable";
    return result;
  }
  result->bytes = g_bytes_new_take(buffer, buffer_length);
  result->mime_type = g_strdup("image/png");
  return result;
}

void convert_image_in_thread(GTask* task, gpointer, gpointer task_data,
                             GCancellable*) {
  g_task_return_pointer(task,
                        convert_image(static_cast<ImageJob*>(task_data)),
                        free_image_result);
}

FlValue* image_result(const gchar* mime_type, GBytes* bytes) {
  gsize length = 0;
  const auto* data =
      static_cast<const guint8*>(g_bytes_get_data(bytes, &length));
  FlValue* result = fl_value_new_map();
  fl_value_set_string_take(result, "kind", fl_value_new_string("image"));
  fl_value_set_string_take(result, "mimeType", fl_value_new_string(mime_type));
  fl_value_set_string_take(result, "bytes",
                           fl_value_new_uint8_list(data, length));
  return result;
}

FlValue* image_error_result(const gchar* error) {
  FlValue* result = fl_value_new_map();
  fl_value_set_string_take(result, "kind", fl_value_new_string("imageError"));
  fl_value_set_string_take(result, "error", fl_value_new_string(error));
  return result;
}

void request_next_image_target(ClipboardRead* read);

void image_converted(GObject*, GAsyncResult* result, gpointer user_data) {
  auto* read = static_cast<ClipboardRead*>(user_data);
  auto* image = static_cast<ImageResult*>(
      g_task_propagate_pointer(G_TASK(result), nullptr));
  if (image == nullptr) {
    // Only a cancelled task returns nothing.
    respond(read, nullptr);
    return;
  }
  if (image->error != nullptr) {
    read->image_error = image->error;
    free_image_result(image);
    request_next_image_target(read);
    return;
  }
  g_autoptr(FlValue) value = image_result(image->mime_type, image->bytes);
  free_image_result(image);
  respond(read, value);
}

void clipboard_image_received(GtkClipboard*, GtkSelectionData* data,
                              gpointer user_data) {
  auto* read = static_cast<ClipboardRead*>(user_data);
  const gint length = data == nullptr ? 0 : gtk_selection_data_get_length(data);
  if (length <= 0) {
    read->image_error = "unreadable";
    request_next_image_target(read);
    return;
  }
  auto* job = g_new0(ImageJob, 1);
  job->bytes = g_bytes_new(gtk_selection_data_get_data(data),
                           static_cast<gsize>(length));
  job->mime_type = gdk_atom_name(gtk_selection_data_get_target(data));
  g_autoptr(GTask) task =
      g_task_new(nullptr, read->cancellable, image_converted, read);
  g_task_set_task_data(task, job, free_image_job);
  g_task_run_in_thread(task, convert_image_in_thread);
}

void request_next_image_target(ClipboardRead* read) {
  if (g_cancellable_is_cancelled(read->cancellable)) {
    respond(read, nullptr);
    return;
  }
  if (read->image_targets == nullptr) {
    g_autoptr(FlValue) result = image_error_result(read->image_error);
    respond(read, result);
    return;
  }
  auto target = static_cast<GdkAtom>(read->image_targets->data);
  read->image_targets =
      g_list_delete_link(read->image_targets, read->image_targets);
  gtk_clipboard_request_contents(read->clipboard, target,
                                 clipboard_image_received, read);
}

gboolean has_target(GdkAtom* targets, gint count, GdkAtom target) {
  for (gint i = 0; i < count; i++) {
    if (targets[i] == target) {
      return TRUE;
    }
  }
  return FALSE;
}

// The formats sent as they are, in order of preference, then every other
// format GdkPixbuf can decode, in the order the source offers them.
GList* image_targets(GdkAtom* targets, gint count) {
  GList* result = nullptr;
  for (const char* name : kImageTypes) {
    GdkAtom atom = gdk_atom_intern_static_string(name);
    if (has_target(targets, count, atom)) {
      result = g_list_append(result, atom);
    }
  }
  GtkTargetList* decodable = gtk_target_list_new(nullptr, 0);
  gtk_target_list_add_image_targets(decodable, 0, FALSE);
  for (gint i = 0; i < count; i++) {
    if (gtk_target_list_find(decodable, targets[i], nullptr) &&
        g_list_find(result, targets[i]) == nullptr) {
      result = g_list_append(result, targets[i]);
    }
  }
  gtk_target_list_unref(decodable);
  return result;
}

// An image wins over everything else, then copied files; with neither the
// paste stays text, which Flutter's own clipboard handles. An image that
// none of its formats yield is reported, so the paste does not quietly
// turn into whatever text came with it.
void clipboard_targets_received(GtkClipboard* clipboard, GdkAtom* targets,
                                gint count, gpointer user_data) {
  auto* read = static_cast<ClipboardRead*>(user_data);
  if (targets == nullptr || count <= 0 ||
      g_cancellable_is_cancelled(read->cancellable)) {
    respond(read, nullptr);
    return;
  }
  read->image_targets = image_targets(targets, count);
  if (read->image_targets != nullptr) {
    request_next_image_target(read);
    return;
  }
  GdkAtom uri_list = gdk_atom_intern_static_string(kUriList);
  read->wants_uri_list = has_target(targets, count, uri_list);
  for (const char* name : kPortalTypes) {
    GdkAtom atom = gdk_atom_intern_static_string(name);
    if (has_target(targets, count, atom)) {
      gtk_clipboard_request_contents(clipboard, atom,
                                     clipboard_portal_key_received, read);
      return;
    }
  }
  if (read->wants_uri_list) {
    gtk_clipboard_request_contents(clipboard, uri_list,
                                   clipboard_uri_list_received, read);
    return;
  }
  respond(read, nullptr);
}

void method_call_cb(FlMethodChannel*, FlMethodCall* method_call,
                    gpointer user_data) {
  auto* transfer = static_cast<Transfer*>(user_data);
  if (strcmp(fl_method_call_get_name(method_call), "read") != 0) {
    fl_method_call_respond_not_implemented(method_call, nullptr);
    return;
  }
  auto* read = g_new0(ClipboardRead, 1);
  read->method_call = FL_METHOD_CALL(g_object_ref(method_call));
  read->clipboard = gtk_widget_get_clipboard(transfer->widget,
                                             GDK_SELECTION_CLIPBOARD);
  read->cancellable = G_CANCELLABLE(g_object_ref(transfer->cancellable));
  gtk_clipboard_request_targets(read->clipboard, clipboard_targets_received,
                                read);
}

void view_destroyed(GtkWidget*, gpointer user_data) {
  g_cancellable_cancel(static_cast<Transfer*>(user_data)->cancellable);
}

}  // namespace

void attachment_transfer_register(FlView* view, FlBinaryMessenger* messenger) {
  // Lives as long as the view, which lives as long as the process.
  auto* transfer = g_new0(Transfer, 1);
  transfer->widget = GTK_WIDGET(view);
  transfer->cancellable = g_cancellable_new();
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  transfer->channel =
      fl_method_channel_new(messenger, kChannelName, FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(transfer->channel, method_call_cb,
                                            transfer, nullptr);

  gtk_drag_dest_set(transfer->widget, static_cast<GtkDestDefaults>(0),
                    nullptr, 0, GDK_ACTION_COPY);
  g_signal_connect(transfer->widget, "drag-motion",
                   G_CALLBACK(drag_motion_cb), transfer);
  g_signal_connect(transfer->widget, "drag-leave", G_CALLBACK(drag_leave_cb),
                   transfer);
  g_signal_connect(transfer->widget, "drag-drop", G_CALLBACK(drag_drop_cb),
                   transfer);
  g_signal_connect(transfer->widget, "drag-data-received",
                   G_CALLBACK(drag_data_received_cb), transfer);
  g_signal_connect(transfer->widget, "destroy", G_CALLBACK(view_destroyed),
                   transfer);
}
