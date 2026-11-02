#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>

#include "flutter_window.h"
#include "single_instance.h"
#include "utils.h"

namespace {

void ShowStartupMessage(UINT icon, const wchar_t* english,
                        const wchar_t* simplified_chinese) {
  const LANGID language = ::GetUserDefaultUILanguage();
  const bool chinese =
      PRIMARYLANGID(language) == LANG_CHINESE &&
      (SUBLANGID(language) == SUBLANG_CHINESE_SIMPLIFIED ||
       SUBLANGID(language) == SUBLANG_CHINESE_SINGAPORE);
  ::MessageBoxW(nullptr, chinese ? simplified_chinese : english, L"Meteor",
                MB_OK | icon);
}

}  // namespace

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  // Decided before Flutter starts, since a second engine would open the
  // running instance's crypto store.
  SingleInstance single_instance;
  switch (single_instance.Acquire(command_line_arguments)) {
    case SingleInstance::Outcome::kAcquired:
      break;
    case SingleInstance::Outcome::kAlreadyRunning:
      return EXIT_SUCCESS;
    case SingleInstance::Outcome::kRunningElsewhere:
      ShowStartupMessage(
          MB_ICONINFORMATION,
          L"Meteor is already running for this Windows user, but its window "
          L"can't be shown here, for example because it runs in another "
          L"session.",
          L"当前 Windows 用户已在运行 Meteor，但无法在这里显示它的窗口，"
          L"例如它运行在另一个会话中。");
      return EXIT_SUCCESS;
    case SingleInstance::Outcome::kLockUnavailable:
      ShowStartupMessage(
          MB_ICONERROR,
          L"Meteor can't start because it can't lock its data directory.",
          L"Meteor 无法锁定数据目录，因此无法启动。");
      return EXIT_FAILURE;
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  flutter::DartProject project(L"data");

  project.set_dart_entrypoint_arguments(command_line_arguments);

  FlutterWindow window(project, single_instance, command_line_arguments);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(1280, 720);
  if (!window.Create(L"Meteor", origin, size)) {
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();
  return EXIT_SUCCESS;
}
