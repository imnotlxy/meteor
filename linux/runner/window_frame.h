#ifndef RUNNER_WINDOW_FRAME_H_
#define RUNNER_WINDOW_FRAME_H_

#include <flutter_linux/flutter_linux.h>
#include <gtk/gtk.h>

// Decorates the window before it is shown: either Meteor's GtkHeaderBar
// tinted with the colors Flutter last reported, or, when the user enabled
// "Use system title bar", only a window title for the desktop to draw.
void window_frame_install(GtkWindow* window);

// Exposes the title bar setting and the header bar colors to Flutter.
void window_frame_register_channel(GtkWindow* window,
                                   FlBinaryMessenger* messenger);

#endif  // RUNNER_WINDOW_FRAME_H_
