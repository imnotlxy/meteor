#ifndef RUNNER_SINGLE_INSTANCE_H_
#define RUNNER_SINGLE_INSTANCE_H_

#include <windows.h>

#include <string>
#include <vector>

// Keeps Meteor to one process per data directory, since two processes would
// share one crypto store.
//
// Exclusion comes from an exclusive lock on a file in the data directory,
// which the system releases when the process exits or crashes, so it holds
// across logon sessions of the same user. Activating the running window is a
// separate, best-effort channel inside the logon session: a session mutex
// that picks one candidate, plus the published window handle, all in a
// private namespace that only the current user can open. A later launch in
// the same session hands its command line arguments to that window with
// WM_COPYDATA and exits before Flutter starts.
class SingleInstance {
 public:
  enum class Outcome {
    // This process holds the lock and should start Flutter.
    kAcquired,
    // Another process holds the lock; the arguments went to its window, or it
    // cannot be reached from here. The caller should exit quietly.
    kAlreadyRunning,
    // Another process holds the lock, and no running instance in this session
    // could be asked to show its window: it runs in another logon session of
    // this user, or failed to set up its session channel. The caller should
    // tell the user and exit.
    kRunningElsewhere,
    // The lock file could not be opened, so exclusion cannot be guaranteed.
    // The caller should tell the user and exit with a failure.
    kLockUnavailable,
  };

  SingleInstance();
  ~SingleInstance();

  SingleInstance(const SingleInstance&) = delete;
  SingleInstance& operator=(const SingleInstance&) = delete;

  // Decides whether this process becomes the instance, forwarding
  // |arguments| to the running one if not. Waits while a running instance in
  // this session is starting up or shutting down, without a timeout.
  Outcome Acquire(const std::vector<std::string>& arguments);

  // Makes |window| reachable for later launches in this session.
  void Publish(HWND window);

  // Stops later launches from forwarding to the published window, so they
  // wait for this process to exit instead.
  void Retract();

  // Decodes WM_COPYDATA |data| sent by a later launch. Returns false if the
  // message did not come from one or is malformed.
  static bool DecodeArguments(const COPYDATASTRUCT& data,
                              std::vector<std::string>* arguments);

 private:
  enum class LockResult { kLocked, kBusy, kFailed };
  enum class ForwardResult { kDelivered, kUnreachable, kWindowGone };

  // The data shared through the session channel's file mapping.
  struct PublishedWindow {
    HWND window;
    DWORD process_id;
  };

  bool OpenLockFile();
  // Locks the lock file, waiting for it to be released if |wait|.
  LockResult TryLock(bool wait);
  bool OpenSessionChannel();
  ForwardResult Forward(const std::vector<std::string>& arguments);

  HANDLE lock_file_ = INVALID_HANDLE_VALUE;
  bool locked_ = false;

  HANDLE boundary_ = nullptr;
  HANDLE namespace_ = nullptr;
  HANDLE session_mutex_ = nullptr;
  HANDLE ready_event_ = nullptr;
  HANDLE window_mapping_ = nullptr;
  PublishedWindow* published_window_ = nullptr;
  bool holds_session_mutex_ = false;
};

#endif  // RUNNER_SINGLE_INSTANCE_H_
