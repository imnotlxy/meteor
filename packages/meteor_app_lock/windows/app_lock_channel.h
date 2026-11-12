#ifndef METEOR_APP_LOCK_APP_LOCK_CHANNEL_H_
#define METEOR_APP_LOCK_APP_LOCK_CHANNEL_H_

#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <flutter/plugin_registrar_windows.h>
#include <windows.h>

#include <map>
#include <memory>
#include <optional>
#include <string>

#include "answer_queue.h"

namespace meteor_app_lock {

// The `cc.lxy.meteor/app_lock` channel: asks Windows Hello to verify the
// user. Windows answers on a thread of its own, which leaves the answer in
// an `AnswerQueue` and posts a message to the app's window; that arrives on
// the platform thread, where the channel must be answered. The message only
// wakes: what it carries is ignored, as anyone can post one.
class AppLockChannel : public flutter::Plugin {
 public:
  static void RegisterWithRegistrar(flutter::PluginRegistrarWindows* registrar);

  explicit AppLockChannel(flutter::PluginRegistrarWindows* registrar);
  ~AppLockChannel() override;

  AppLockChannel(const AppLockChannel&) = delete;
  AppLockChannel& operator=(const AppLockChannel&) = delete;

 private:
  using Result = flutter::MethodResult<flutter::EncodableValue>;

  void HandleMethodCall(const flutter::MethodCall<flutter::EncodableValue>& call,
                        std::unique_ptr<Result> result);
  void CheckAvailability(std::unique_ptr<Result> result);
  void Authenticate(const std::string& reason, std::unique_ptr<Result> result);

  // Keeps `result` until the request the return value names is answered.
  AnswerQueue::Request Keep(RequestKind kind, std::unique_ptr<Result> result);
  std::optional<LRESULT> HandleWindowMessage(HWND window, UINT message,
                                             WPARAM wparam, LPARAM lparam);
  HWND TopLevelWindow() const;

  flutter::PluginRegistrarWindows* registrar_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
  int window_proc_delegate_ = -1;
  // Shared with the completion handlers, which may outlive the channel.
  std::shared_ptr<AnswerQueue> answers_ = std::make_shared<AnswerQueue>();
  std::map<AnswerQueue::Request, std::unique_ptr<Result>> waiting_;
};

}  // namespace meteor_app_lock

#endif  // METEOR_APP_LOCK_APP_LOCK_CHANNEL_H_
