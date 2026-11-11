#include "platform_thread.h"

namespace meteor_media {

namespace {

constexpr UINT kWorkMessage = WM_APP + 0x51;
constexpr wchar_t kWindowClass[] = L"MeteorMediaPlatformThread";

using Work = std::function<void()>;

}  // namespace

std::shared_ptr<PlatformThread> PlatformThread::Create() {
  HINSTANCE instance = ::GetModuleHandle(nullptr);
  WNDCLASSEXW window_class{};
  window_class.cbSize = sizeof(window_class);
  window_class.lpfnWndProc = &PlatformThread::WindowProc;
  window_class.hInstance = instance;
  window_class.lpszClassName = kWindowClass;
  // A second engine registers the class again, which fails harmlessly.
  ::RegisterClassExW(&window_class);
  HWND window = ::CreateWindowExW(0, kWindowClass, L"", 0, 0, 0, 0, 0,
                                  HWND_MESSAGE, nullptr, instance, nullptr);
  if (!window) {
    return nullptr;
  }
  return std::shared_ptr<PlatformThread>(new PlatformThread(window));
}

PlatformThread::PlatformThread(HWND window) : window_(window) {}

PlatformThread::~PlatformThread() { Stop(); }

void PlatformThread::Post(Work work) {
  auto posted = std::make_unique<Work>(std::move(work));
  std::lock_guard<std::mutex> lock(mutex_);
  if (window_ && ::PostMessage(window_, kWorkMessage, 0,
                               reinterpret_cast<LPARAM>(posted.get()))) {
    posted.release();
  }
}

void PlatformThread::Stop() {
  HWND window;
  {
    std::lock_guard<std::mutex> lock(mutex_);
    window = window_;
    window_ = nullptr;
  }
  if (!window) {
    return;
  }
  MSG message;
  while (
      ::PeekMessage(&message, window, kWorkMessage, kWorkMessage, PM_REMOVE)) {
    delete reinterpret_cast<Work*>(message.lParam);
  }
  ::DestroyWindow(window);
}

// static
LRESULT CALLBACK PlatformThread::WindowProc(HWND window, UINT message,
                                            WPARAM wparam, LPARAM lparam) {
  if (message != kWorkMessage) {
    return ::DefWindowProc(window, message, wparam, lparam);
  }
  std::unique_ptr<Work> work(reinterpret_cast<Work*>(lparam));
  (*work)();
  return 0;
}

}  // namespace meteor_media
