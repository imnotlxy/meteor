#include "image_clipboard.h"

#include <cstring>

namespace {

constexpr char kChannelName[] = "cc.lxy.meteor/image_clipboard";
constexpr char kPng[] = "image/png";

struct ImageClipboard {
  FlMethodChannel* channel;
  GtkWidget* widget;
};

// What the clipboard offers until another app takes it over.
struct OfferedImage {
  GBytes* png;
  GBytes* original;
  GdkAtom original_target;
};

void offered_image_free(OfferedImage* image) {
  g_bytes_unref(image->png);
  if (image->original != nullptr) {
    g_bytes_unref(image->original);
  }
  g_free(image);
}

void set_selection_bytes(GtkSelectionData* data, GdkAtom target,
                         GBytes* bytes) {
  gsize length = 0;
  const auto* contents =
      static_cast<const guchar*>(g_bytes_get_data(bytes, &length));
  gtk_selection_data_set(data, target, 8, contents,
                         static_cast<gint>(length));
}

void clipboard_get_cb(GtkClipboard*, GtkSelectionData* data, guint,
                      gpointer user_data) {
  auto* image = static_cast<OfferedImage*>(user_data);
  const GdkAtom target = gtk_selection_data_get_target(data);
  if (image->original != nullptr && target == image->original_target) {
    set_selection_bytes(data, target, image->original);
  } else {
    set_selection_bytes(data, gdk_atom_intern_static_string(kPng), image->png);
  }
}

void clipboard_clear_cb(GtkClipboard*, gpointer user_data) {
  offered_image_free(static_cast<OfferedImage*>(user_data));
}

GBytes* bytes_argument(FlValue* args, const gchar* key) {
  FlValue* value = fl_value_lookup_string(args, key);
  if (value == nullptr || fl_value_get_type(value) != FL_VALUE_TYPE_UINT8_LIST ||
      fl_value_get_length(value) == 0) {
    return nullptr;
  }
  return g_bytes_new(fl_value_get_uint8_list(value),
                     fl_value_get_length(value));
}

const gchar* string_argument(FlValue* args, const gchar* key) {
  FlValue* value = fl_value_lookup_string(args, key);
  return value != nullptr && fl_value_get_type(value) == FL_VALUE_TYPE_STRING
             ? fl_value_get_string(value)
             : nullptr;
}

void write_image(ImageClipboard* clipboard, FlMethodCall* method_call) {
  FlValue* args = fl_method_call_get_args(method_call);
  if (args == nullptr || fl_value_get_type(args) != FL_VALUE_TYPE_MAP) {
    fl_method_call_respond_error(method_call, "invalid", "Expected a map",
                                 nullptr, nullptr);
    return;
  }
  GBytes* png = bytes_argument(args, "png");
  if (png == nullptr) {
    fl_method_call_respond_error(method_call, "invalid", "No PNG data",
                                 nullptr, nullptr);
    return;
  }
  auto* image = g_new0(OfferedImage, 1);
  image->png = png;
  const gchar* original_type = string_argument(args, "originalMimeType");
  if (original_type != nullptr && g_str_has_prefix(original_type, "image/") &&
      strcmp(original_type, kPng) != 0) {
    image->original = bytes_argument(args, "original");
    image->original_target = gdk_atom_intern(original_type, FALSE);
  }

  GtkTargetList* list = gtk_target_list_new(nullptr, 0);
  // The original goes first: apps that take it, e.g. an animated GIF, get it
  // as it was sent.
  if (image->original != nullptr) {
    gtk_target_list_add(list, image->original_target, 0, 0);
  }
  gtk_target_list_add(list, gdk_atom_intern_static_string(kPng), 0, 0);
  gint target_count = 0;
  GtkTargetEntry* targets = gtk_target_table_new_from_list(list, &target_count);
  gtk_target_list_unref(list);

  GtkClipboard* system_clipboard =
      gtk_widget_get_clipboard(clipboard->widget, GDK_SELECTION_CLIPBOARD);
  const gboolean taken = gtk_clipboard_set_with_data(
      system_clipboard, targets, target_count, clipboard_get_cb,
      clipboard_clear_cb, image);
  if (taken) {
    // Lets a clipboard manager keep the image once the app quits.
    gtk_clipboard_set_can_store(system_clipboard, targets, target_count);
  } else {
    offered_image_free(image);
  }
  gtk_target_table_free(targets, target_count);

  if (taken) {
    fl_method_call_respond_success(method_call, nullptr, nullptr);
  } else {
    fl_method_call_respond_error(method_call, "unavailable",
                                 "The clipboard could not be taken over",
                                 nullptr, nullptr);
  }
}

void method_call_cb(FlMethodChannel*, FlMethodCall* method_call,
                    gpointer user_data) {
  if (strcmp(fl_method_call_get_name(method_call), "write") != 0) {
    fl_method_call_respond_not_implemented(method_call, nullptr);
    return;
  }
  write_image(static_cast<ImageClipboard*>(user_data), method_call);
}

}  // namespace

void image_clipboard_register(FlView* view, FlBinaryMessenger* messenger) {
  // Lives as long as the view, which lives as long as the process.
  auto* clipboard = g_new0(ImageClipboard, 1);
  clipboard->widget = GTK_WIDGET(view);
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  clipboard->channel =
      fl_method_channel_new(messenger, kChannelName, FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(clipboard->channel, method_call_cb,
                                            clipboard, nullptr);
}
