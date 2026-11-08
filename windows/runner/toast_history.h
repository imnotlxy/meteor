#ifndef RUNNER_TOAST_HISTORY_H_
#define RUNNER_TOAST_HISTORY_H_

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>

#include <memory>

// Tells Dart which of the app's toasts the Action Center holds, with the tag
// and `launch` argument of each, on the `cc.lxy.meteor/toast_history`
// channel, so that the toasts of calls an earlier run left can be found and
// taken back. The notifications plugin tells only their tags.
class ToastHistory {
 public:
  ToastHistory() = default;
  ~ToastHistory() = default;

  ToastHistory(const ToastHistory&) = delete;
  ToastHistory& operator=(const ToastHistory&) = delete;

  void Attach(flutter::BinaryMessenger* messenger);
  void Detach();

 private:
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
};

#endif  // RUNNER_TOAST_HISTORY_H_
