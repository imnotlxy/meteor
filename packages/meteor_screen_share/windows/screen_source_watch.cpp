#include "screen_source_watch.h"

#include <dwmapi.h>
#include <flutter/standard_method_codec.h>

#include <utility>
#include <vector>

namespace meteor_screen_share {

namespace {

constexpr wchar_t kCheckWindowClass[] = L"MeteorScreenSourceCheck";
constexpr UINT kCheckMessage = WM_APP + 1;

// Which plugin each WinEvent hook belongs to; touched on the platform thread
// only, where the hooks are set and their events delivered.
std::map<HWINEVENTHOOK, ScreenSourceWatchPlugin*>& HookOwners() {
  static std::map<HWINEVENTHOOK, ScreenSourceWatchPlugin*> owners;
  return owners;
}

std::optional<int64_t> IntArgument(const flutter::EncodableMap& arguments,
                                   const char* key) {
  const auto entry = arguments.find(flutter::EncodableValue(key));
  if (entry == arguments.end()) return std::nullopt;
  if (const auto* value = std::get_if<int32_t>(&entry->second)) return *value;
  if (const auto* value = std::get_if<int64_t>(&entry->second)) return *value;
  return std::nullopt;
}

const std::string* StringArgument(const flutter::EncodableMap& arguments,
                                  const char* key) {
  const auto entry = arguments.find(flutter::EncodableValue(key));
  if (entry == arguments.end()) return nullptr;
  return std::get_if<std::string>(&entry->second);
}

std::optional<uint64_t> SourceNumber(const std::string& source) {
  if (source.empty() || source.size() > 20) return std::nullopt;
  uint64_t number = 0;
  for (const char digit : source) {
    if (digit < '0' || digit > '9') return std::nullopt;
    const uint64_t next = number * 10 + static_cast<uint64_t>(digit - '0');
    if (next / 10 != number) return std::nullopt;
    number = next;
  }
  return number;
}

// The name of the active display device at `index`, as WebRTC numbers the
// screens it lists.
std::optional<std::wstring> ActiveDisplay(DWORD index) {
  DISPLAY_DEVICEW device{};
  device.cb = sizeof(device);
  if (!EnumDisplayDevicesW(nullptr, index, &device, 0) ||
      !(device.StateFlags & DISPLAY_DEVICE_ACTIVE)) {
    return std::nullopt;
  }
  return std::wstring(device.DeviceName);
}

}  // namespace

void ScreenSourceWatchPlugin::RegisterWithRegistrar(
    flutter::PluginRegistrarWindows* registrar) {
  registrar->AddPlugin(std::make_unique<ScreenSourceWatchPlugin>(registrar));
}

ScreenSourceWatchPlugin::ScreenSourceWatchPlugin(
    flutter::PluginRegistrarWindows* registrar)
    : registrar_(registrar),
      channel_(std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          registrar->messenger(), "cc.lxy.meteor/screen_sources",
          &flutter::StandardMethodCodec::GetInstance())) {
  channel_->SetMethodCallHandler([this](const auto& call, auto result) {
    HandleMethodCall(call, std::move(result));
  });
  top_level_delegate_ = registrar_->RegisterTopLevelWindowProcDelegate(
      [this](HWND window, UINT message, WPARAM wparam, LPARAM lparam) {
        return HandleTopLevelMessage(window, message, wparam, lparam);
      });

  WNDCLASSW window_class{};
  window_class.lpfnWndProc = CheckWindowProc;
  window_class.hInstance = GetModuleHandleW(nullptr);
  window_class.lpszClassName = kCheckWindowClass;
  RegisterClassW(&window_class);
  check_window_ = CreateWindowExW(0, kCheckWindowClass, L"", 0, 0, 0, 0, 0,
                                  HWND_MESSAGE, nullptr,
                                  GetModuleHandleW(nullptr), nullptr);
  if (check_window_) {
    SetWindowLongPtrW(check_window_, GWLP_USERDATA,
                      reinterpret_cast<LONG_PTR>(this));
  }
}

ScreenSourceWatchPlugin::~ScreenSourceWatchPlugin() {
  DropAll();
  registrar_->UnregisterTopLevelWindowProcDelegate(top_level_delegate_);
  channel_->SetMethodCallHandler(nullptr);
  if (check_window_) DestroyWindow(check_window_);
}

void ScreenSourceWatchPlugin::HandleMethodCall(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  const auto* arguments = std::get_if<flutter::EncodableMap>(call.arguments());
  const std::string& method = call.method_name();
  if (method == "forget") {
    DropAll();
    result->Success();
    return;
  }
  if (!arguments) {
    result->Error("arguments", "Expected a map of arguments.");
    return;
  }
  const auto id = IntArgument(*arguments, "watch");
  if (!id) {
    result->Error("arguments", "Expected the watch's id.");
    return;
  }
  if (method == "watch") {
    const auto* source = StringArgument(*arguments, "source");
    if (!source) {
      result->Error("arguments", "Expected the source to watch.");
      return;
    }
    Drop(*id);
    result->Success(flutter::EncodableValue(Start(*id, *source)));
  } else if (method == "unwatch") {
    Drop(*id);
    result->Success();
  } else {
    result->NotImplemented();
  }
}

bool ScreenSourceWatchPlugin::Start(int64_t id, const std::string& source) {
  const auto number = SourceNumber(source);
  if (!number) return false;
  Watch watch;
  // A window's handle keeps a reuse count in its upper bits, which starts
  // at one, so it is never as small as the index of a display device.
  const HWND window = reinterpret_cast<HWND>(static_cast<uintptr_t>(*number));
  if (IsWindow(window)) {
    watch.window = window;
    DWORD process_id = 0;
    const DWORD thread_id = GetWindowThreadProcessId(window, &process_id);
    if (thread_id == 0) return false;
    // EVENT_OBJECT_SHOW lies between DESTROY and HIDE; a check for it finds
    // the window still there.
    const std::pair<DWORD, DWORD> events[] = {
        {EVENT_SYSTEM_MINIMIZESTART, EVENT_SYSTEM_MINIMIZESTART},
        {EVENT_OBJECT_DESTROY, EVENT_OBJECT_HIDE},
        {EVENT_OBJECT_CLOAKED, EVENT_OBJECT_CLOAKED},
    };
    for (const auto& [first, last] : events) {
      const HWINEVENTHOOK hook =
          SetWinEventHook(first, last, nullptr, OnWinEvent, process_id, 0,
                          WINEVENT_OUTOFCONTEXT);
      if (!hook) continue;
      HookOwners()[hook] = this;
      watch.hooks.push_back(hook);
    }
    // An elevated process cannot be opened; its windows are still destroyed
    // one by one when it quits by itself.
    watch.process = OpenProcess(SYNCHRONIZE, FALSE, process_id);
    if (watch.process && check_window_ &&
        !RegisterWaitForSingleObject(&watch.process_exit, watch.process,
                                     OnProcessExit, check_window_, INFINITE,
                                     WT_EXECUTEONLYONCE)) {
      watch.process_exit = nullptr;
    }
  } else {
    if (*number > MAXDWORD) return false;
    const auto device = ActiveDisplay(static_cast<DWORD>(*number));
    if (!device) return false;
    watch.screen = static_cast<DWORD>(*number);
    watch.device = *device;
  }
  watches_[id] = std::move(watch);
  // The window may have gone before the hooks were set.
  if (!IsCapturable(watches_[id])) {
    Drop(id);
    return false;
  }
  return true;
}

void ScreenSourceWatchPlugin::Drop(int64_t id) {
  const auto found = watches_.find(id);
  if (found == watches_.end()) return;
  Watch& watch = found->second;
  for (const HWINEVENTHOOK hook : watch.hooks) {
    UnhookWinEvent(hook);
    HookOwners().erase(hook);
  }
  // Waits for a callback under way, so that none posts to a window that is
  // destroyed later.
  if (watch.process_exit) UnregisterWaitEx(watch.process_exit, INVALID_HANDLE_VALUE);
  if (watch.process) CloseHandle(watch.process);
  watches_.erase(found);
}

void ScreenSourceWatchPlugin::DropAll() {
  while (!watches_.empty()) Drop(watches_.begin()->first);
}

bool ScreenSourceWatchPlugin::IsCapturable(const Watch& watch) {
  if (watch.window) {
    BOOL cloaked = FALSE;
    if (FAILED(DwmGetWindowAttribute(watch.window, DWMWA_CLOAKED, &cloaked,
                                     sizeof(cloaked)))) {
      cloaked = FALSE;
    }
    return IsWindow(watch.window) && IsWindowVisible(watch.window) &&
           !IsIconic(watch.window) && !cloaked;
  }
  const auto device = ActiveDisplay(watch.screen);
  return device && *device == watch.device;
}

void ScreenSourceWatchPlugin::Check() {
  std::vector<int64_t> gone;
  for (const auto& [id, watch] : watches_) {
    if (!IsCapturable(watch)) gone.push_back(id);
  }
  for (const int64_t id : gone) {
    Drop(id);
    channel_->InvokeMethod(
        "gone", std::make_unique<flutter::EncodableValue>(flutter::EncodableMap{
                    {flutter::EncodableValue("watch"),
                     flutter::EncodableValue(id)}}));
  }
}

std::optional<LRESULT> ScreenSourceWatchPlugin::HandleTopLevelMessage(
    HWND, UINT message, WPARAM, LPARAM) {
  if (message == WM_DISPLAYCHANGE) Check();
  return std::nullopt;
}

void CALLBACK ScreenSourceWatchPlugin::OnWinEvent(HWINEVENTHOOK hook, DWORD,
                                                  HWND window, LONG object,
                                                  LONG child, DWORD, DWORD) {
  if (object != OBJID_WINDOW || child != CHILDID_SELF) return;
  const auto owner = HookOwners().find(hook);
  if (owner == HookOwners().end()) return;
  for (const auto& [id, watch] : owner->second->watches_) {
    if (watch.window == window) {
      owner->second->Check();
      return;
    }
  }
}

void CALLBACK ScreenSourceWatchPlugin::OnProcessExit(void* context, BOOLEAN) {
  PostMessageW(static_cast<HWND>(context), kCheckMessage, 0, 0);
}

LRESULT CALLBACK ScreenSourceWatchPlugin::CheckWindowProc(HWND window,
                                                          UINT message,
                                                          WPARAM wparam,
                                                          LPARAM lparam) {
  if (message == kCheckMessage) {
    auto* plugin = reinterpret_cast<ScreenSourceWatchPlugin*>(
        GetWindowLongPtrW(window, GWLP_USERDATA));
    if (plugin) plugin->Check();
    return 0;
  }
  return DefWindowProcW(window, message, wparam, lparam);
}

}  // namespace meteor_screen_share
