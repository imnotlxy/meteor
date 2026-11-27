#include "notification_activation.h"

#include <cstring>

struct _NotificationActivation {
  FlMethodChannel* channel;
  gboolean is_dart_listening;
  FlValue* pending;
  void (*show_window)(GApplication*);
};

namespace {

constexpr char kChannelName[] = "cc.lxy.meteor/notification_activation";
constexpr char kActionName[] = "open-notification";

FlValue* target_of(GVariant* parameter) {
  const gchar* account = nullptr;
  const gchar* room = nullptr;
  const gchar* event = nullptr;
  g_variant_get(parameter, "(&s&s&s)", &account, &room, &event);
  FlValue* target = fl_value_new_list();
  fl_value_append_take(target, fl_value_new_string(account));
  fl_value_append_take(target, fl_value_new_string(room));
  fl_value_append_take(target, fl_value_new_string(event));
  return target;
}

void deliver(NotificationActivation* activation, FlValue* target) {
  if (activation->channel == nullptr || !activation->is_dart_listening) {
    g_clear_pointer(&activation->pending, fl_value_unref);
    activation->pending = fl_value_ref(target);
    return;
  }
  fl_method_channel_invoke_method(activation->channel, "open", target, nullptr,
                                  nullptr, nullptr);
}

void activate_cb(GSimpleAction* action, GVariant* parameter,
                 gpointer user_data) {
  auto* activation = static_cast<NotificationActivation*>(user_data);
  GApplication* application = G_APPLICATION(
      g_object_get_data(G_OBJECT(action), "meteor-application"));
  activation->show_window(application);
  g_autoptr(FlValue) target = target_of(parameter);
  deliver(activation, target);
}

void method_call_cb(FlMethodChannel* channel, FlMethodCall* method_call,
                    gpointer user_data) {
  auto* activation = static_cast<NotificationActivation*>(user_data);
  const gchar* method = fl_method_call_get_name(method_call);

  g_autoptr(FlMethodResponse) response = nullptr;
  if (strcmp(method, "listen") == 0) {
    activation->is_dart_listening = TRUE;
    g_autoptr(FlValue) pending = activation->pending != nullptr
                                     ? activation->pending
                                     : fl_value_new_null();
    activation->pending = nullptr;
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(pending));
  } else {
    response = FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
  }

  g_autoptr(GError) error = nullptr;
  if (!fl_method_call_respond(method_call, response, &error)) {
    g_warning("Failed to respond to %s: %s", method, error->message);
  }
}

}  // namespace

NotificationActivation* notification_activation_new() {
  return g_new0(NotificationActivation, 1);
}

void notification_activation_free(NotificationActivation* activation) {
  if (activation == nullptr) {
    return;
  }
  g_clear_object(&activation->channel);
  g_clear_pointer(&activation->pending, fl_value_unref);
  g_free(activation);
}

void notification_activation_add_action(NotificationActivation* activation,
                                        GApplication* application,
                                        void (*show_window)(GApplication*)) {
  activation->show_window = show_window;
  g_autoptr(GSimpleAction) action =
      g_simple_action_new(kActionName, G_VARIANT_TYPE("(sss)"));
  g_object_set_data(G_OBJECT(action), "meteor-application", application);
  g_signal_connect(action, "activate", G_CALLBACK(activate_cb), activation);
  g_action_map_add_action(G_ACTION_MAP(application), G_ACTION(action));
}

void notification_activation_register_channel(
    NotificationActivation* activation, FlBinaryMessenger* messenger) {
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  g_clear_object(&activation->channel);
  activation->channel = fl_method_channel_new(messenger, kChannelName,
                                              FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(activation->channel,
                                            method_call_cb, activation, nullptr);
}
