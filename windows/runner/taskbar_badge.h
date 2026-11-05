#ifndef RUNNER_TASKBAR_BADGE_H_
#define RUNNER_TASKBAR_BADGE_H_

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <windows.h>

#include <shobjidl.h>
#include <wrl/client.h>

#include <memory>
#include <string>

// Shows the label Dart sends on the `cc.lxy.meteor/taskbar_badge` channel as
// the overlay icon of the window's taskbar button. An empty label removes it.
class TaskbarBadge {
 public:
  TaskbarBadge();
  ~TaskbarBadge();

  TaskbarBadge(const TaskbarBadge&) = delete;
  TaskbarBadge& operator=(const TaskbarBadge&) = delete;

  void Attach(flutter::BinaryMessenger* messenger, HWND window);
  void Detach();

  // To be given every message of the window. The taskbar forgets overlays
  // when Explorer restarts and takes none before the button exists, and both
  // are announced with a message.
  void OnWindowMessage(UINT message);

 private:
  void Apply();

  const UINT taskbar_button_created_message_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
  HWND window_ = nullptr;
  ULONG_PTR gdiplus_token_ = 0;
  Microsoft::WRL::ComPtr<ITaskbarList3> taskbar_;
  std::wstring label_;
  std::wstring description_;
};

#endif  // RUNNER_TASKBAR_BADGE_H_
