#ifndef METEOR_SCREEN_SHARE_SCREEN_SOURCE_WATCH_H_
#define METEOR_SCREEN_SHARE_SCREEN_SOURCE_WATCH_H_

#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <flutter/plugin_registrar_windows.h>
#include <windows.h>

#include <cstdint>
#include <map>
#include <memory>
#include <optional>
#include <string>
#include <vector>

namespace meteor_screen_share {

// Tells Dart, on the `cc.lxy.meteor/screen_sources` channel, when a window or
// screen that flutter_webrtc captures goes away. flutter_webrtc's capturer
// stops when its window is closed, but tells nobody, so a call would go on
// showing the last frame.
//
// A window is also gone once it is minimized, hidden or cloaked (as on
// another virtual desktop): WebRTC captures it as a 1x1 frame then, which
// flutter_webrtc's pipeline fails on and never sends anything again, even
// once the window is back.
//
// Whether the window is still there is looked at whenever the system
// destroys, hides, minimizes or cloaks a window of the window's process, and
// when the process exits, as nothing says that a process which was killed
// destroys its windows one by one. A screen is gone once its display device
// is no longer active, which is looked at whenever the displays change.
class ScreenSourceWatchPlugin : public flutter::Plugin {
 public:
  static void RegisterWithRegistrar(flutter::PluginRegistrarWindows* registrar);

  explicit ScreenSourceWatchPlugin(flutter::PluginRegistrarWindows* registrar);
  ~ScreenSourceWatchPlugin() override;

  ScreenSourceWatchPlugin(const ScreenSourceWatchPlugin&) = delete;
  ScreenSourceWatchPlugin& operator=(const ScreenSourceWatchPlugin&) = delete;

 private:
  struct Watch {
    HWND window = nullptr;
    std::vector<HWINEVENTHOOK> hooks;
    HANDLE process = nullptr;
    HANDLE process_exit = nullptr;

    DWORD screen = 0;
    std::wstring device;
  };

  void HandleMethodCall(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);

  // Whether there was a window or screen named `source` to watch.
  bool Start(int64_t id, const std::string& source);
  void Drop(int64_t id);
  void DropAll();

  // Tells Dart of every watch whose source is gone, and drops it.
  void Check();

  std::optional<LRESULT> HandleTopLevelMessage(HWND window, UINT message,
                                               WPARAM wparam, LPARAM lparam);

  static void CALLBACK OnWinEvent(HWINEVENTHOOK hook, DWORD event, HWND window,
                                  LONG object, LONG child, DWORD thread,
                                  DWORD time);
  static void CALLBACK OnProcessExit(void* context, BOOLEAN timed_out);
  static LRESULT CALLBACK CheckWindowProc(HWND window, UINT message,
                                          WPARAM wparam, LPARAM lparam);

  static bool IsCapturable(const Watch& watch);

  flutter::PluginRegistrarWindows* registrar_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
  int top_level_delegate_ = 0;

  // Where a thread pool thread asks for a check when a process exits, as
  // replies to Dart go from the platform thread.
  HWND check_window_ = nullptr;

  std::map<int64_t, Watch> watches_;
};

}  // namespace meteor_screen_share

#endif  // METEOR_SCREEN_SHARE_SCREEN_SOURCE_WATCH_H_
