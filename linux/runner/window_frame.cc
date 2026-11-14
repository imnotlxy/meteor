#include "window_frame.h"

#ifdef GDK_WINDOWING_X11
#include <gdk/gdkx.h>
#endif

#include <cerrno>
#include <cstring>

namespace {

constexpr char kChannelName[] = "cc.lxy.meteor/window_frame";
constexpr char kFrameDataKey[] = "meteor-window-frame";
constexpr char kHeaderBarStyleClass[] = "meteor";

constexpr char kWindowGroup[] = "Window";
constexpr char kUseSystemTitleBarKey[] = "UseSystemTitleBar";
constexpr char kHeaderBarGroup[] = "HeaderBar";
constexpr char kBackgroundKey[] = "Background";
constexpr char kForegroundKey[] = "Foreground";
constexpr char kSecondaryForegroundKey[] = "SecondaryForeground";
constexpr char kDarkKey[] = "Dark";
constexpr guint kColorsSaveDelayMs = 1000;

struct HeaderBarColors {
  guint32 background;
  guint32 foreground;
  guint32 secondary_foreground;
  gboolean dark;
};

struct WindowFrame {
  GtkWindow* window;
  gboolean is_header_bar_active;
  gboolean has_colors;
  HeaderBarColors colors;
  gboolean has_unsaved_colors;
  guint colors_save_source;
  GtkCssProvider* css_provider;
  FlMethodChannel* channel;
};

// The runner has to know the title bar choice before Flutter starts, so it
// lives in a key file of its own instead of the app's settings.json.
gchar* settings_path() {
  return g_build_filename(g_get_user_config_dir(), APPLICATION_ID, "linux.ini",
                          nullptr);
}

GKeyFile* load_settings() {
  GKeyFile* settings = g_key_file_new();
  g_autofree gchar* path = settings_path();
  // A missing or unreadable file leaves every option at its default.
  g_key_file_load_from_file(settings, path, G_KEY_FILE_KEEP_COMMENTS, nullptr);
  return settings;
}

gboolean save_settings(GKeyFile* settings, GError** error) {
  g_autofree gchar* path = settings_path();
  g_autofree gchar* directory = g_path_get_dirname(path);
  if (g_mkdir_with_parents(directory, 0700) != 0) {
    g_set_error(error, G_FILE_ERROR, g_file_error_from_errno(errno),
                "Could not create %s", directory);
    return FALSE;
  }
  return g_key_file_save_to_file(settings, path, error);
}

void format_color(guint32 rgb, gchar out[8]) {
  g_snprintf(out, 8, "#%06x", rgb & 0xffffff);
}

gboolean read_color(GKeyFile* settings, const gchar* key, guint32* rgb) {
  g_autofree gchar* value =
      g_key_file_get_string(settings, kHeaderBarGroup, key, nullptr);
  GdkRGBA color;
  if (value == nullptr || !gdk_rgba_parse(&color, value)) {
    return FALSE;
  }
  *rgb = (static_cast<guint32>(color.red * 255 + 0.5) << 16) |
         (static_cast<guint32>(color.green * 255 + 0.5) << 8) |
         static_cast<guint32>(color.blue * 255 + 0.5);
  return TRUE;
}

gboolean read_colors(GKeyFile* settings, HeaderBarColors* colors) {
  if (!read_color(settings, kBackgroundKey, &colors->background) ||
      !read_color(settings, kForegroundKey, &colors->foreground) ||
      !read_color(settings, kSecondaryForegroundKey,
                  &colors->secondary_foreground) ||
      !g_key_file_has_key(settings, kHeaderBarGroup, kDarkKey, nullptr)) {
    return FALSE;
  }
  colors->dark =
      g_key_file_get_boolean(settings, kHeaderBarGroup, kDarkKey, nullptr);
  return TRUE;
}

gboolean colors_equal(const HeaderBarColors* a, const HeaderBarColors* b) {
  return a->background == b->background && a->foreground == b->foreground &&
         a->secondary_foreground == b->secondary_foreground &&
         !a->dark == !b->dark;
}

void write_colors(const HeaderBarColors* colors) {
  g_autoptr(GKeyFile) settings = load_settings();
  gchar color[8];
  format_color(colors->background, color);
  g_key_file_set_string(settings, kHeaderBarGroup, kBackgroundKey, color);
  format_color(colors->foreground, color);
  g_key_file_set_string(settings, kHeaderBarGroup, kForegroundKey, color);
  format_color(colors->secondary_foreground, color);
  g_key_file_set_string(settings, kHeaderBarGroup, kSecondaryForegroundKey,
                        color);
  g_key_file_set_boolean(settings, kHeaderBarGroup, kDarkKey, colors->dark);

  g_autoptr(GError) error = nullptr;
  if (!save_settings(settings, &error)) {
    g_warning("Failed to save header bar colors: %s", error->message);
  }
}

void save_colors_now(WindowFrame* frame) {
  g_clear_handle_id(&frame->colors_save_source, g_source_remove);
  if (frame->has_unsaved_colors) {
    frame->has_unsaved_colors = FALSE;
    write_colors(&frame->colors);
  }
}

gboolean colors_save_timeout_cb(gpointer user_data) {
  auto* frame = static_cast<WindowFrame*>(user_data);
  frame->colors_save_source = 0;
  save_colors_now(frame);
  return G_SOURCE_REMOVE;
}

// Every page push or pop may change the colors, so rewriting the file is
// delayed until they settle; quitting saves whatever is still pending.
void schedule_colors_save(WindowFrame* frame) {
  frame->has_unsaved_colors = TRUE;
  g_clear_handle_id(&frame->colors_save_source, g_source_remove);
  frame->colors_save_source =
      g_timeout_add(kColorsSaveDelayMs, colors_save_timeout_cb, frame);
}

// Flutter quits the application without destroying its window, so pending
// colors are saved on shutdown as well as when the window goes away.
void application_shutdown_cb(GtkWindow* window) {
  auto* frame = static_cast<WindowFrame*>(
      g_object_get_data(G_OBJECT(window), kFrameDataKey));
  if (frame != nullptr) {
    save_colors_now(frame);
  }
}

void window_frame_free(gpointer data) {
  auto* frame = static_cast<WindowFrame*>(data);
  save_colors_now(frame);
  g_clear_object(&frame->css_provider);
  g_clear_object(&frame->channel);
  g_free(frame);
}

// Only the bar itself and its labels are restyled. Window buttons stay
// entirely theme-drawn because themes such as Breeze paint them with image
// assets that any button background override would cover; the dark-variant
// preference keeps their icons legible on the tinted bar instead.
void apply_colors(WindowFrame* frame) {
  gchar background[8], foreground[8], secondary_foreground[8];
  format_color(frame->colors.background, background);
  format_color(frame->colors.foreground, foreground);
  format_color(frame->colors.secondary_foreground, secondary_foreground);

  g_autofree gchar* css = g_strdup_printf(
      "headerbar.meteor, headerbar.meteor:backdrop {"
      "  background-color: %s;"
      "  background-image: none;"
      "  border-color: %s;"
      "  box-shadow: none;"
      "  color: %s;"
      "}"
      "headerbar.meteor .title { color: %s; }"
      "headerbar.meteor .subtitle, headerbar.meteor:backdrop .title {"
      "  color: %s;"
      "}",
      background, background, foreground, foreground, secondary_foreground);
  gtk_css_provider_load_from_data(frame->css_provider, css, -1, nullptr);

  // GTK loads the theme again whenever the preference is set, even to the
  // value it has, which would hold up colors that follow an animation.
  GtkSettings* settings = gtk_settings_get_default();
  gboolean prefers_dark = FALSE;
  g_object_get(settings, "gtk-application-prefer-dark-theme", &prefers_dark,
               nullptr);
  if (!prefers_dark != !frame->colors.dark) {
    g_object_set(settings, "gtk-application-prefer-dark-theme",
                 frame->colors.dark, nullptr);
  }
}

gboolean is_x11_display() {
#ifdef GDK_WINDOWING_X11
  return GDK_IS_X11_DISPLAY(gdk_display_get_default());
#else
  return FALSE;
#endif
}

FlMethodResponse* get_state(WindowFrame* frame) {
  g_autoptr(GKeyFile) settings = load_settings();
  g_autoptr(FlValue) result = fl_value_new_map();
  fl_value_set_string_take(
      result, "useSystemTitleBar",
      fl_value_new_bool(g_key_file_get_boolean(settings, kWindowGroup,
                                               kUseSystemTitleBarKey, nullptr)));
  fl_value_set_string_take(result, "isHeaderBarActive",
                           fl_value_new_bool(frame->is_header_bar_active));
  fl_value_set_string_take(result, "isX11", fl_value_new_bool(is_x11_display()));
  return FL_METHOD_RESPONSE(fl_method_success_response_new(result));
}

FlMethodResponse* set_use_system_title_bar(FlValue* args) {
  if (args == nullptr || fl_value_get_type(args) != FL_VALUE_TYPE_BOOL) {
    return FL_METHOD_RESPONSE(fl_method_error_response_new(
        "bad_args", "Expected a bool", nullptr));
  }

  g_autoptr(GKeyFile) settings = load_settings();
  g_key_file_set_boolean(settings, kWindowGroup, kUseSystemTitleBarKey,
                         fl_value_get_bool(args));
  g_autoptr(GError) error = nullptr;
  if (!save_settings(settings, &error)) {
    return FL_METHOD_RESPONSE(
        fl_method_error_response_new("save_failed", error->message, nullptr));
  }
  return FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
}

gboolean lookup_color(FlValue* args, const gchar* key, guint32* rgb) {
  FlValue* value = fl_value_lookup_string(args, key);
  if (value == nullptr || fl_value_get_type(value) != FL_VALUE_TYPE_INT) {
    return FALSE;
  }
  *rgb = static_cast<guint32>(fl_value_get_int(value)) & 0xffffff;
  return TRUE;
}

FlMethodResponse* set_header_bar_colors(WindowFrame* frame, FlValue* args) {
  HeaderBarColors colors;
  FlValue* dark = args != nullptr && fl_value_get_type(args) == FL_VALUE_TYPE_MAP
                      ? fl_value_lookup_string(args, "dark")
                      : nullptr;
  if (dark == nullptr || fl_value_get_type(dark) != FL_VALUE_TYPE_BOOL ||
      !lookup_color(args, "background", &colors.background) ||
      !lookup_color(args, "foreground", &colors.foreground) ||
      !lookup_color(args, "secondaryForeground",
                    &colors.secondary_foreground)) {
    return FL_METHOD_RESPONSE(fl_method_error_response_new(
        "bad_args", "Expected header bar colors", nullptr));
  }
  colors.dark = fl_value_get_bool(dark);

  if (frame->is_header_bar_active &&
      !(frame->has_colors && colors_equal(&frame->colors, &colors))) {
    frame->colors = colors;
    frame->has_colors = TRUE;
    apply_colors(frame);
    // Remembered so the next launch shows the bar in these colors right away
    // instead of flashing the theme's default before Flutter reports them.
    schedule_colors_save(frame);
  }
  return FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
}

void method_call_cb(FlMethodChannel* channel, FlMethodCall* method_call,
                    gpointer user_data) {
  auto* frame = static_cast<WindowFrame*>(user_data);
  const gchar* method = fl_method_call_get_name(method_call);
  FlValue* args = fl_method_call_get_args(method_call);

  g_autoptr(FlMethodResponse) response = nullptr;
  if (strcmp(method, "getState") == 0) {
    response = get_state(frame);
  } else if (strcmp(method, "setUseSystemTitleBar") == 0) {
    response = set_use_system_title_bar(args);
  } else if (strcmp(method, "setHeaderBarColors") == 0) {
    response = set_header_bar_colors(frame, args);
  } else if (strcmp(method, "hide") == 0) {
    // The app goes on without its window, see CameraQuestionExit. Launching
    // it again presents the window.
    gtk_widget_hide(GTK_WIDGET(frame->window));
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else {
    response = FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
  }

  g_autoptr(GError) error = nullptr;
  if (!fl_method_call_respond(method_call, response, &error)) {
    g_warning("Failed to respond to %s: %s", method, error->message);
  }
}

}  // namespace

void window_frame_install(GtkWindow* window) {
  auto* frame = g_new0(WindowFrame, 1);
  frame->window = window;
  g_object_set_data_full(G_OBJECT(window), kFrameDataKey, frame,
                         window_frame_free);

  gtk_window_set_title(window, "Meteor");

  g_autoptr(GKeyFile) settings = load_settings();
  if (g_key_file_get_boolean(settings, kWindowGroup, kUseSystemTitleBarKey,
                             nullptr)) {
    return;
  }

  frame->is_header_bar_active = TRUE;
  g_signal_connect_object(gtk_window_get_application(window), "shutdown",
                          G_CALLBACK(application_shutdown_cb), window,
                          G_CONNECT_SWAPPED);
  frame->css_provider = gtk_css_provider_new();
  gtk_style_context_add_provider_for_screen(
      gtk_window_get_screen(window), GTK_STYLE_PROVIDER(frame->css_provider),
      GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);

  GtkWidget* header_bar = gtk_header_bar_new();
  gtk_style_context_add_class(gtk_widget_get_style_context(header_bar),
                              kHeaderBarStyleClass);
  gtk_header_bar_set_title(GTK_HEADER_BAR(header_bar), "Meteor");
  gtk_header_bar_set_show_close_button(GTK_HEADER_BAR(header_bar), TRUE);
  gtk_widget_show(header_bar);
  gtk_window_set_titlebar(window, header_bar);

  if (read_colors(settings, &frame->colors)) {
    frame->has_colors = TRUE;
    apply_colors(frame);
  }
}

void window_frame_register_channel(GtkWindow* window,
                                   FlBinaryMessenger* messenger) {
  auto* frame = static_cast<WindowFrame*>(
      g_object_get_data(G_OBJECT(window), kFrameDataKey));
  g_return_if_fail(frame != nullptr);

  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  frame->channel = fl_method_channel_new(messenger, kChannelName,
                                         FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(frame->channel, method_call_cb,
                                            frame, nullptr);
}
