#ifndef RUNNER_NOTIFICATION_ACTIVATION_H_
#define RUNNER_NOTIFICATION_ACTIVATION_H_

#include <flutter_linux/flutter_linux.h>

// Hands Dart the notifications clicked while their process had ended, which
// the notification portal reports as the app's `open-notification` action:
// the account, room and event of each, on the
// `cc.lxy.meteor/notification_activation` channel. Such a click may start the
// app, so until Dart listens the latest one is kept.
typedef struct _NotificationActivation NotificationActivation;

NotificationActivation* notification_activation_new();

void notification_activation_free(NotificationActivation* activation);

// Adds the `open-notification` action, whose parameter is `(sss)`: account
// (empty for none), room, event. Clicking shows the window, through
// `show_window`, before Dart hears of it.
void notification_activation_add_action(NotificationActivation* activation,
                                        GApplication* application,
                                        void (*show_window)(GApplication*));

void notification_activation_register_channel(
    NotificationActivation* activation, FlBinaryMessenger* messenger);

#endif  // RUNNER_NOTIFICATION_ACTIVATION_H_
