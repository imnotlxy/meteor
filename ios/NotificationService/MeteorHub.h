#ifndef MeteorHub_h
#define MeteorHub_h

// Blocking entry points of the Rust hub (`native/hub/src/ffi/mod.rs`) linked
// statically into the notification service extension.

/// Resolves an `event_id_only` push into a JSON `PushNotificationData`
/// document. Returns NULL on invalid input; free the result with
/// `meteor_string_free`.
char *meteor_fetch_notification(const char *data_dir, const char *room_id, const char *event_id);

void meteor_string_free(char *s);

#endif /* MeteorHub_h */
