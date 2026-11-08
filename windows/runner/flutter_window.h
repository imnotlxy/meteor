#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/encodable_value.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>

#include <memory>
#include <string>
#include <vector>

#include "single_instance.h"
#include "system_links.h"
#include "taskbar_badge.h"
#include "toast_history.h"
#include "win32_window.h"
#include "window_attention.h"

// A window that does nothing but host a Flutter view.
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|,
  // launched with |arguments| excluding the binary name. The window is
  // published to |single_instance| while it exists.
  FlutterWindow(const flutter::DartProject& project,
                SingleInstance& single_instance,
                const std::vector<std::string>& arguments);
  virtual ~FlutterWindow();

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  // Handles a later launch of Meteor with |arguments|, excluding the binary
  // name.
  void OnRelaunch(const std::vector<std::string>& arguments);

  // Brings the window to the front, restoring it if minimized.
  void Raise();

  // The project to run.
  flutter::DartProject project_;

  SingleInstance& single_instance_;

  SystemLinks system_links_;

  TaskbarBadge taskbar_badge_;
  ToastHistory toast_history_;

  WindowAttention window_attention_;

  // Lets Dart raise the window, as a notification click needs.
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      window_channel_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
