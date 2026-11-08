#include "window_attention.h"

#include <flutter/standard_method_codec.h>

#include <string>
#include <utility>

namespace {

constexpr char kChannelName[] = "cc.lxy.meteor/window_attention";

void Flash(HWND window, DWORD flags) {
  FLASHWINFO info{};
  info.cbSize = sizeof(info);
  info.hwnd = window;
  info.dwFlags = flags;
  // With FLASHW_TIMERNOFG, until the window comes to the foreground; the
  // app stops it sooner once the call stops ringing.
  info.uCount = 0;
  info.dwTimeout = 0;
  ::FlashWindowEx(&info);
}

}  // namespace

void WindowAttention::Attach(flutter::BinaryMessenger* messenger, HWND window,
                             std::function<void()> raise) {
  window_ = window;
  raise_ = std::move(raise);
  channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      messenger, kChannelName, &flutter::StandardMethodCodec::GetInstance());
  channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        const std::string& method = call.method_name();
        if (method == "request") {
          Request();
        } else if (method == "clear") {
          Clear();
        } else if (method == "present") {
          // Windows hands the foreground right over with the toast's
          // activation; there is no token to pass along.
          raise_();
        } else {
          result->NotImplemented();
          return;
        }
        result->Success();
      });
}

void WindowAttention::Detach() {
  if (channel_) {
    channel_->SetMethodCallHandler(nullptr);
  }
  channel_ = nullptr;
  window_ = nullptr;
}

void WindowAttention::Request() {
  if (!window_ || ::GetForegroundWindow() == window_) {
    return;
  }
  Flash(window_, FLASHW_ALL | FLASHW_TIMERNOFG);
}

void WindowAttention::Clear() {
  if (window_) {
    Flash(window_, FLASHW_STOP);
  }
}
