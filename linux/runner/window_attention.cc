#include "window_attention.h"

#include <cstring>

namespace {

constexpr char kChannelName[] = "cc.lxy.meteor/window_attention";
constexpr char kDataKey[] = "meteor-window-attention";

struct WindowAttention {
  GtkWindow* window;
  FlMethodChannel* channel;
};

void window_attention_free(gpointer data) {
  auto* attention = static_cast<WindowAttention*>(data);
  g_clear_object(&attention->channel);
  g_free(attention);
}

// Only the X11 urgency hint asks for attention, as it is the only request
// the app can take back once the call stops ringing. GTK has no such hint on
// Wayland, where compositors take a window presenting itself without an
// activation token as asking for attention, and keep it so until the window
// is focused. There the call's notification, which is taken back, is what
// draws the user to it.
void request(GtkWindow* window) {
  if (!gtk_window_is_active(window)) {
    gtk_window_set_urgency_hint(window, TRUE);
  }
}

// Only for what the user did, whose activation token the window is raised
// with; never to ask for attention, see request.
void present(GtkWindow* window, FlValue* args) {
  FlValue* token =
      args != nullptr && fl_value_get_type(args) == FL_VALUE_TYPE_MAP
          ? fl_value_lookup_string(args, "activationToken")
          : nullptr;
  // Compositors raise a window only with the token of what the user did.
  if (token != nullptr && fl_value_get_type(token) == FL_VALUE_TYPE_STRING) {
    gtk_window_set_startup_id(window, fl_value_get_string(token));
  }
  gtk_window_present(window);
}

void method_call_cb(FlMethodChannel* channel, FlMethodCall* method_call,
                    gpointer user_data) {
  auto* attention = static_cast<WindowAttention*>(user_data);
  const gchar* method = fl_method_call_get_name(method_call);

  g_autoptr(FlMethodResponse) response = nullptr;
  if (strcmp(method, "request") == 0) {
    request(attention->window);
  } else if (strcmp(method, "clear") == 0) {
    gtk_window_set_urgency_hint(attention->window, FALSE);
  } else if (strcmp(method, "present") == 0) {
    present(attention->window, fl_method_call_get_args(method_call));
  } else {
    response = FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
  }
  if (response == nullptr) {
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  }

  g_autoptr(GError) error = nullptr;
  if (!fl_method_call_respond(method_call, response, &error)) {
    g_warning("Failed to respond to %s: %s", method, error->message);
  }
}

gboolean focus_in_cb(GtkWindow* window, GdkEvent* event, gpointer user_data) {
  gtk_window_set_urgency_hint(window, FALSE);
  return FALSE;
}

}  // namespace

void window_attention_register_channel(GtkWindow* window,
                                       FlBinaryMessenger* messenger) {
  auto* attention = g_new0(WindowAttention, 1);
  attention->window = window;
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  attention->channel = fl_method_channel_new(messenger, kChannelName,
                                             FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(attention->channel, method_call_cb,
                                            attention, nullptr);
  g_object_set_data_full(G_OBJECT(window), kDataKey, attention,
                         window_attention_free);
  g_signal_connect(window, "focus-in-event", G_CALLBACK(focus_in_cb), nullptr);
}
