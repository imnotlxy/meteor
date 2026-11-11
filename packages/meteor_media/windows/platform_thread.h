#ifndef METEOR_MEDIA_PLATFORM_THREAD_H_
#define METEOR_MEDIA_PLATFORM_THREAD_H_

#include <windows.h>

#include <functional>
#include <memory>
#include <mutex>

namespace meteor_media {

// Runs work posted from any thread on the platform thread, where Flutter's
// channels and texture registrar must be used, through a message-only
// window. Work posted after `Stop` is dropped, so threads that outlive the
// engine never reach it.
class PlatformThread {
 public:
  // Null without a window to post to.
  static std::shared_ptr<PlatformThread> Create();

  ~PlatformThread();

  PlatformThread(const PlatformThread&) = delete;
  PlatformThread& operator=(const PlatformThread&) = delete;

  void Post(std::function<void()> work);

  // On the platform thread: drops what is still waiting.
  void Stop();

 private:
  explicit PlatformThread(HWND window);

  static LRESULT CALLBACK WindowProc(HWND window, UINT message, WPARAM wparam,
                                     LPARAM lparam);

  std::mutex mutex_;
  HWND window_;
};

}  // namespace meteor_media

#endif  // METEOR_MEDIA_PLATFORM_THREAD_H_
