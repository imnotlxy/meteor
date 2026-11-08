#include "flutter_window.h"

#include <flutter/standard_method_codec.h>

#include <optional>

#include "flutter/generated_plugin_registrant.h"

FlutterWindow::FlutterWindow(const flutter::DartProject& project,
                             SingleInstance& single_instance,
                             const std::vector<std::string>& arguments)
    : project_(project), single_instance_(single_instance) {
  system_links_.ReceiveArguments(arguments);
}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  system_links_.Attach(flutter_controller_->engine()->messenger());
  taskbar_badge_.Attach(flutter_controller_->engine()->messenger(), GetHandle());
  toast_history_.Attach(flutter_controller_->engine()->messenger());
  window_attention_.Attach(flutter_controller_->engine()->messenger(),
                           GetHandle(), [this]() { Raise(); });
  window_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "cc.lxy.meteor/window",
          &flutter::StandardMethodCodec::GetInstance());
  window_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        if (call.method_name() != "raise") {
          result->NotImplemented();
          return;
        }
        Raise();
        result->Success();
      });
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  single_instance_.Publish(GetHandle());
  return true;
}

void FlutterWindow::OnDestroy() {
  single_instance_.Retract();
  system_links_.Detach();
  taskbar_badge_.Detach();
  toast_history_.Detach();
  window_attention_.Detach();
  window_channel_ = nullptr;
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  taskbar_badge_.OnWindowMessage(message);

  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
    case WM_COPYDATA: {
      std::vector<std::string> arguments;
      if (SingleInstance::DecodeArguments(
              *reinterpret_cast<const COPYDATASTRUCT*>(lparam), &arguments)) {
        OnRelaunch(arguments);
        return TRUE;
      }
      break;
    }
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}

void FlutterWindow::OnRelaunch(
    const std::vector<std::string>& arguments) {
  system_links_.ReceiveArguments(arguments);
  Raise();
}

void FlutterWindow::Raise() {
  HWND window = GetHandle();
  // Before its first frame the window is still hidden; it shows itself then.
  if (!::IsWindowVisible(window)) {
    return;
  }
  if (::IsIconic(window)) {
    ::ShowWindow(window, SW_RESTORE);
  }
  ::SetForegroundWindow(window);
}
