#include "system_links.h"

#include <cstring>

struct _SystemLinks {
  FlMethodChannel* channel;
  gboolean is_dart_listening;
  gchar* pending_link;
};

namespace {

constexpr char kChannelName[] = "cc.lxy.meteor/system_links";

// Dart decides whether a URL names something in Matrix; this only keeps
// options and file paths out.
gboolean is_link_argument(const gchar* argument) {
  g_autofree gchar* scheme = g_uri_parse_scheme(argument);
  return scheme != nullptr &&
         (g_ascii_strcasecmp(scheme, "matrix") == 0 ||
          g_ascii_strcasecmp(scheme, "https") == 0 ||
          g_ascii_strcasecmp(scheme, "http") == 0);
}

void deliver(SystemLinks* links, const gchar* link) {
  if (links->channel == nullptr || !links->is_dart_listening) {
    g_free(links->pending_link);
    links->pending_link = g_strdup(link);
    return;
  }
  g_autoptr(FlValue) argument = fl_value_new_string(link);
  fl_method_channel_invoke_method(links->channel, "open", argument, nullptr,
                                  nullptr, nullptr);
}

void method_call_cb(FlMethodChannel* channel, FlMethodCall* method_call,
                    gpointer user_data) {
  auto* links = static_cast<SystemLinks*>(user_data);
  const gchar* method = fl_method_call_get_name(method_call);

  g_autoptr(FlMethodResponse) response = nullptr;
  if (strcmp(method, "listen") == 0) {
    links->is_dart_listening = TRUE;
    g_autoptr(FlValue) pending_link =
        links->pending_link == nullptr
            ? fl_value_new_null()
            : fl_value_new_string(links->pending_link);
    g_clear_pointer(&links->pending_link, g_free);
    response =
        FL_METHOD_RESPONSE(fl_method_success_response_new(pending_link));
  } else {
    response = FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
  }

  g_autoptr(GError) error = nullptr;
  if (!fl_method_call_respond(method_call, response, &error)) {
    g_warning("Failed to respond to %s: %s", method, error->message);
  }
}

}  // namespace

SystemLinks* system_links_new() { return g_new0(SystemLinks, 1); }

void system_links_free(SystemLinks* links) {
  if (links == nullptr) {
    return;
  }
  g_clear_object(&links->channel);
  g_free(links->pending_link);
  g_free(links);
}

void system_links_receive_arguments(SystemLinks* links,
                                    const gchar* const* arguments) {
  const gchar* link = nullptr;
  for (const gchar* const* argument = arguments;
       argument != nullptr && *argument != nullptr; ++argument) {
    if (is_link_argument(*argument)) {
      link = *argument;
    }
  }
  if (link != nullptr) {
    deliver(links, link);
  }
}

void system_links_register_channel(SystemLinks* links,
                                   FlBinaryMessenger* messenger) {
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  g_clear_object(&links->channel);
  links->channel = fl_method_channel_new(messenger, kChannelName,
                                         FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(links->channel, method_call_cb,
                                            links, nullptr);
}
