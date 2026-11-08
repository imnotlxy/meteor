#ifndef RUNNER_WINDOW_ATTENTION_H_
#define RUNNER_WINDOW_ATTENTION_H_

#include <flutter_linux/flutter_linux.h>
#include <gtk/gtk.h>

// Lets Dart have the window ask for the user's attention while a call rings,
// and bring it forward when the user answers from a notification, on the
// `cc.lxy.meteor/window_attention` channel.
void window_attention_register_channel(GtkWindow* window,
                                       FlBinaryMessenger* messenger);

#endif  // RUNNER_WINDOW_ATTENTION_H_
