#ifndef RUNNER_SYSTEM_LINKS_H_
#define RUNNER_SYSTEM_LINKS_H_

#include <flutter_linux/flutter_linux.h>

// Passes the Matrix links Meteor is launched with, or that later launches
// forward over D-Bus, to Dart on the `cc.lxy.meteor/system_links` channel.
// Until Dart listens, only the latest link is kept.
typedef struct _SystemLinks SystemLinks;

SystemLinks* system_links_new();

void system_links_free(SystemLinks* links);

// Takes the link, if any, from a launch's arguments, excluding the binary
// name.
void system_links_receive_arguments(SystemLinks* links,
                                    const gchar* const* arguments);

void system_links_register_channel(SystemLinks* links,
                                   FlBinaryMessenger* messenger);

#endif  // RUNNER_SYSTEM_LINKS_H_
