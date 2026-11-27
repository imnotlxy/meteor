#include "my_application.h"

#include <flutter_linux/flutter_linux.h>
#ifdef GDK_WINDOWING_X11
#include <gdk/gdkx.h>
#endif

#include "flutter/generated_plugin_registrant.h"
#include "notification_activation.h"
#include "system_links.h"
#include "window_attention.h"
#include "window_frame.h"

struct _MyApplication {
  GtkApplication parent_instance;
  char** dart_entrypoint_arguments;
  // Token of the launch currently being handled, which entitles it to raise
  // a window.
  gchar* activation_token;
  SystemLinks* system_links;
  NotificationActivation* notification_activation;
};

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

// Called when first Flutter frame received.
static void first_frame_cb(MyApplication* self, FlView* view) {
  gtk_widget_show(gtk_widget_get_toplevel(GTK_WIDGET(view)));
}

// Sets the window icon from the bundle, so the window shows it even when the
// app runs without an installed desktop file, e.g. under `flutter run`.
static void set_window_icon(GtkWindow* window) {
  g_autofree gchar* executable = g_file_read_link("/proc/self/exe", nullptr);
  if (executable == nullptr) {
    return;
  }
  g_autofree gchar* bundle_dir = g_path_get_dirname(executable);
  g_autofree gchar* icon_path =
      g_build_filename(bundle_dir, "data", "app_icon.png", nullptr);
  gtk_window_set_icon_from_file(window, icon_path, nullptr);
}

// Presents the existing window or creates the first one.
static void my_application_show_window(MyApplication* self) {
  GtkWindow* existing_window =
      gtk_application_get_active_window(GTK_APPLICATION(self));
  if (existing_window != nullptr) {
    // GTK on Wayland does not pick up a relaunch's token by itself, and
    // compositors refuse to raise a window without one.
    if (self->activation_token != nullptr) {
      gtk_window_set_startup_id(existing_window, self->activation_token);
    }
    gtk_window_present(existing_window);
    return;
  }

  GtkWindow* window =
      GTK_WINDOW(gtk_application_window_new(GTK_APPLICATION(self)));
  if (self->activation_token != nullptr) {
    gtk_window_set_startup_id(window, self->activation_token);
  }

  window_frame_install(window);

  gtk_window_set_default_size(window, 1280, 720);
  set_window_icon(window);

  g_autoptr(FlDartProject) project = fl_dart_project_new();
  fl_dart_project_set_dart_entrypoint_arguments(
      project, self->dart_entrypoint_arguments);

  FlView* view = fl_view_new(project);
  GdkRGBA background_color;
  // Background defaults to black, override it here if necessary, e.g. #00000000
  // for transparent.
  gdk_rgba_parse(&background_color, "#000000");
  fl_view_set_background_color(view, &background_color);
  gtk_widget_show(GTK_WIDGET(view));
  gtk_container_add(GTK_CONTAINER(window), GTK_WIDGET(view));

  // Show the window when Flutter renders.
  // Requires the view to be realized so we can start rendering.
  g_signal_connect_swapped(view, "first-frame", G_CALLBACK(first_frame_cb),
                           self);
  gtk_widget_realize(GTK_WIDGET(view));

  fl_register_plugins(FL_PLUGIN_REGISTRY(view));
  g_autoptr(FlPluginRegistrar) window_frame_registrar =
      fl_plugin_registry_get_registrar_for_plugin(FL_PLUGIN_REGISTRY(view),
                                                  "MeteorWindowFrame");
  window_frame_register_channel(
      window, fl_plugin_registrar_get_messenger(window_frame_registrar));
  window_attention_register_channel(
      window, fl_plugin_registrar_get_messenger(window_frame_registrar));
  g_autoptr(FlPluginRegistrar) system_links_registrar =
      fl_plugin_registry_get_registrar_for_plugin(FL_PLUGIN_REGISTRY(view),
                                                  "MeteorSystemLinks");
  system_links_register_channel(
      self->system_links,
      fl_plugin_registrar_get_messenger(system_links_registrar));
  g_autoptr(FlPluginRegistrar) notification_activation_registrar =
      fl_plugin_registry_get_registrar_for_plugin(
          FL_PLUGIN_REGISTRY(view), "MeteorNotificationActivation");
  notification_activation_register_channel(
      self->notification_activation,
      fl_plugin_registrar_get_messenger(notification_activation_registrar));

  gtk_widget_grab_focus(GTK_WIDGET(view));
}

// Implements GApplication::activate.
static void my_application_activate(GApplication* application) {
  my_application_show_window(MY_APPLICATION(application));
}

// Implements GApplication::command_line.
//
// Only the primary instance runs this: a later launch forwards its command
// line here over D-Bus and exits, so two processes never share one crypto
// store. Links handed to such a launch arrive in its arguments here too.
static gint my_application_command_line(GApplication* application,
                                        GApplicationCommandLine* command_line) {
  MyApplication* self = MY_APPLICATION(application);
  gint argc = 0;
  g_auto(GStrv) arguments =
      g_application_command_line_get_arguments(command_line, &argc);
  if (self->dart_entrypoint_arguments == nullptr) {
    // Strip out the first argument as it is the binary name.
    self->dart_entrypoint_arguments = g_strdupv(arguments + 1);
  }
  if (argc > 0) {
    system_links_receive_arguments(self->system_links, arguments + 1);
  }

  // Not g_application_activate(): it would emit again with this process's
  // own platform data and replace the launch's activation token.
  my_application_show_window(self);
  return 0;
}

// Implements GApplication::handle_local_options.
//
// Registers ahead of GApplication, which would exit when the session bus
// forbids owning the app id (e.g. a sandbox policy). Such a launch runs
// unguarded instead, as Meteor did before it became single-instance.
static gint my_application_handle_local_options(GApplication* application,
                                                GVariantDict* options) {
  g_autoptr(GError) error = nullptr;
  if (!g_application_register(application, nullptr, &error) &&
      g_error_matches(error, G_DBUS_ERROR, G_DBUS_ERROR_ACCESS_DENIED)) {
    g_warning("Running without the single-instance guard: %s",
              error->message);
    g_application_set_flags(
        application, static_cast<GApplicationFlags>(
                         g_application_get_flags(application) |
                         G_APPLICATION_NON_UNIQUE));
  }
  return -1;
}

// Implements GApplication::add_platform_data.
//
// Runs in the launching process. GTK 3 only forwards the X11
// DESKTOP_STARTUP_ID, so a Wayland launcher's XDG_ACTIVATION_TOKEN is added
// here, and cleared so child processes don't reuse a spent token.
static void my_application_add_platform_data(GApplication* application,
                                             GVariantBuilder* builder) {
  G_APPLICATION_CLASS(my_application_parent_class)
      ->add_platform_data(application, builder);

  const gchar* token = g_getenv("XDG_ACTIVATION_TOKEN");
  if (token != nullptr && g_utf8_validate(token, -1, nullptr)) {
    g_variant_builder_add(builder, "{sv}", "activation-token",
                          g_variant_new_string(token));
  }
  g_unsetenv("XDG_ACTIVATION_TOKEN");
}

// Implements GApplication::before_emit.
//
// The primary instance's own launch never reaches a GApplicationCommandLine's
// platform data, so the token is taken here for both local and forwarded
// launches.
static void my_application_before_emit(GApplication* application,
                                       GVariant* platform_data) {
  G_APPLICATION_CLASS(my_application_parent_class)
      ->before_emit(application, platform_data);

  MyApplication* self = MY_APPLICATION(application);
  g_clear_pointer(&self->activation_token, g_free);
  if (!g_variant_lookup(platform_data, "activation-token", "s",
                        &self->activation_token)) {
    g_variant_lookup(platform_data, "desktop-startup-id", "s",
                     &self->activation_token);
  }
}

// Implements GApplication::after_emit.
static void my_application_after_emit(GApplication* application,
                                      GVariant* platform_data) {
  g_clear_pointer(&MY_APPLICATION(application)->activation_token, g_free);
  G_APPLICATION_CLASS(my_application_parent_class)
      ->after_emit(application, platform_data);
}

static void my_application_show_window_of(GApplication* application) {
  my_application_show_window(MY_APPLICATION(application));
}

// Implements GApplication::startup.
//
// The primary instance's actions, which the notification portal activates
// over D-Bus, starting the app first if it does not run (the Flatpak's
// cc.lxy.meteor.service with `--gapplication-service`).
static void my_application_startup(GApplication* application) {
  G_APPLICATION_CLASS(my_application_parent_class)->startup(application);
  notification_activation_add_action(
      MY_APPLICATION(application)->notification_activation, application,
      my_application_show_window_of);
}

// Implements GApplication::shutdown.
static void my_application_shutdown(GApplication* application) {
  // MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application shutdown.

  G_APPLICATION_CLASS(my_application_parent_class)->shutdown(application);
}

// Implements GObject::dispose.
static void my_application_dispose(GObject* object) {
  MyApplication* self = MY_APPLICATION(object);
  g_clear_pointer(&self->dart_entrypoint_arguments, g_strfreev);
  g_clear_pointer(&self->activation_token, g_free);
  g_clear_pointer(&self->system_links, system_links_free);
  g_clear_pointer(&self->notification_activation,
                  notification_activation_free);
  G_OBJECT_CLASS(my_application_parent_class)->dispose(object);
}

static void my_application_class_init(MyApplicationClass* klass) {
  G_APPLICATION_CLASS(klass)->activate = my_application_activate;
  G_APPLICATION_CLASS(klass)->command_line = my_application_command_line;
  G_APPLICATION_CLASS(klass)->handle_local_options =
      my_application_handle_local_options;
  G_APPLICATION_CLASS(klass)->add_platform_data =
      my_application_add_platform_data;
  G_APPLICATION_CLASS(klass)->before_emit = my_application_before_emit;
  G_APPLICATION_CLASS(klass)->after_emit = my_application_after_emit;
  G_APPLICATION_CLASS(klass)->startup = my_application_startup;
  G_APPLICATION_CLASS(klass)->shutdown = my_application_shutdown;
  G_OBJECT_CLASS(klass)->dispose = my_application_dispose;
}

static void my_application_init(MyApplication* self) {
  self->system_links = system_links_new();
  self->notification_activation = notification_activation_new();
}

MyApplication* my_application_new() {
  // Set the program name to the application ID, which helps various systems
  // like GTK and desktop environments map this running application to its
  // corresponding .desktop file. This ensures better integration by allowing
  // the application to be recognized beyond its binary name.
  g_set_prgname(APPLICATION_ID);

  return MY_APPLICATION(g_object_new(
      my_application_get_type(), "application-id", APPLICATION_ID, "flags",
      G_APPLICATION_HANDLES_COMMAND_LINE, nullptr));
}
