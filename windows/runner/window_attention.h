#ifndef RUNNER_WINDOW_ATTENTION_H_
#define RUNNER_WINDOW_ATTENTION_H_

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <windows.h>

#include <functional>
#include <memory>

// Lets Dart have the window ask for the user's attention while a call rings,
// by flashing its taskbar button, take that back once the call stops ringing,
// and bring the window forward when the user answers from a toast, on the
// `cc.lxy.meteor/window_attention` channel the Linux runner answers as well.
class WindowAttention {
 public:
  WindowAttention() = default;
  ~WindowAttention() = default;

  WindowAttention(const WindowAttention&) = delete;
  WindowAttention& operator=(const WindowAttention&) = delete;

  // |raise| brings the window forward.
  void Attach(flutter::BinaryMessenger* messenger, HWND window,
              std::function<void()> raise);
  void Detach();

 private:
  void Request();
  void Clear();

  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
  HWND window_ = nullptr;
  std::function<void()> raise_;
};

#endif  // RUNNER_WINDOW_ATTENTION_H_
