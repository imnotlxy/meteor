// Runs DesktopCaptureNotifications, which patch 0006 adds, against a queue
// that this test drains when and on which thread it wants, so that a Stop()
// can come anywhere among what the capture thread tells.

#include <atomic>
#include <condition_variable>
#include <cstdio>
#include <deque>
#include <functional>
#include <future>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include "src/desktop_capture_notifications.h"

using libwebrtc::DesktopCaptureNotifications;

namespace {

int failures = 0;

void expect(bool holds, const char* test, const char* what) {
  if (!holds) {
    std::printf("FAILED %s: %s\n", test, what);
    ++failures;
  }
}

// The observer's thread as a queue drained by hand.
struct Queue {
  std::deque<std::function<void()>> tasks;
  bool draining = false;

  DesktopCaptureNotifications Notifications() {
    return DesktopCaptureNotifications(
        [this](std::function<void()> task) { tasks.push_back(std::move(task)); },
        [this] { return draining; });
  }

  void Drain() {
    draining = true;
    while (!tasks.empty()) {
      auto task = std::move(tasks.front());
      tasks.pop_front();
      task();
    }
    draining = false;
  }

  // Runs `task` as if on the observer's thread, with what is queued left
  // for later.
  void OnThread(const std::function<void()>& task) {
    draining = true;
    task();
    draining = false;
  }
};

bool Fails(const std::function<void()>& run) {
  try {
    run();
  } catch (const CheckFailed&) {
    return true;
  }
  return false;
}

void TellsNothingBeforeACaptureBegins() {
  Queue queue;
  auto notifications = queue.Notifications();
  std::vector<int> told;
  expect(notifications.Ended(), __func__, "none began, so none is running");
  notifications.Tell([&] { told.push_back(1); });
  queue.Drain();
  expect(told.empty(), __func__, "a notice was told");
}

void TellsWhatACaptureFoundInOrder() {
  Queue queue;
  auto notifications = queue.Notifications();
  std::vector<int> told;
  notifications.Begin();
  expect(!notifications.Ended(), __func__, "the capture ended when it began");
  for (int notice = 1; notice <= 3; ++notice) {
    notifications.Tell([&, notice] { told.push_back(notice); });
  }
  expect(told.empty(), __func__, "a notice was told before the observer's thread ran");
  queue.Drain();
  expect(told == std::vector<int>({1, 2, 3}), __func__, "not told 1, 2, 3");
}

void TellsNothingOfACaptureThatEndedBeforeItsNoticesRan() {
  Queue queue;
  auto notifications = queue.Notifications();
  std::vector<int> told;
  notifications.Begin();
  notifications.Tell([&] { told.push_back(1); });
  queue.OnThread([&] { notifications.End(); });
  notifications.Tell([&] { told.push_back(2); });
  queue.Drain();
  expect(told.empty(), __func__, "a notice of the ended capture was told");
  expect(notifications.Ended(), __func__, "the capture did not end");
}

void EndsAmongTheNotices() {
  Queue queue;
  auto notifications = queue.Notifications();
  std::vector<int> told;
  notifications.Begin();
  notifications.Tell([&] { told.push_back(1); });
  // Stop() on the signaling thread, between two notices it runs.
  queue.tasks.push_back([&] { notifications.End(); });
  notifications.Tell([&] { told.push_back(2); });
  queue.Drain();
  expect(told == std::vector<int>({1}), __func__, "not told only what came before the end");
}

void KeepsTheNoticesOfACaptureFromTheNextOne() {
  Queue queue;
  auto notifications = queue.Notifications();
  std::vector<int> told;
  notifications.Begin();
  notifications.Tell([&] { told.push_back(1); });
  // Stop() and then Start() at once, before the first notice ran.
  queue.OnThread([&] { notifications.End(); });
  notifications.Begin();
  notifications.Tell([&] { told.push_back(2); });
  queue.Drain();
  expect(told == std::vector<int>({2}), __func__, "a notice of the stopped capture was told");
}

void EndsOnlyOnTheObserversThread() {
  Queue queue;
  auto notifications = queue.Notifications();
  notifications.Begin();
  expect(Fails([&] { notifications.End(); }), __func__, "ended off the observer's thread");
  expect(!notifications.Ended(), __func__, "ended though it was refused");
}

void TellsOnlyOnTheObserversThread() {
  Queue queue;
  auto notifications = queue.Notifications();
  notifications.Begin();
  notifications.Tell([] {});
  auto task = std::move(queue.tasks.front());
  expect(Fails(task), __func__, "told off the observer's thread");
}

// What tells nothing after End() returned holds with real threads, too.
void TellsNothingAfterTheEndWithThreads() {
  std::mutex lock;
  std::condition_variable woken;
  std::deque<std::function<void()>> tasks;
  std::thread::id observer;
  bool quit = false;
  std::thread observer_thread([&] {
    std::unique_lock<std::mutex> held(lock);
    while (true) {
      woken.wait(held, [&] { return quit || !tasks.empty(); });
      if (tasks.empty()) {
        return;
      }
      auto task = std::move(tasks.front());
      tasks.pop_front();
      held.unlock();
      task();
      held.lock();
    }
  });
  observer = observer_thread.get_id();
  auto post = [&](std::function<void()> task) {
    {
      std::lock_guard<std::mutex> held(lock);
      tasks.push_back(std::move(task));
    }
    woken.notify_one();
  };
  DesktopCaptureNotifications notifications(
      post, [&] { return std::this_thread::get_id() == observer; });

  for (int round = 0; round < 200; ++round) {
    notifications.Begin();
    std::atomic<bool> ended{false};
    std::atomic<int> late{0};
    std::thread capture([&] {
      for (int notice = 0; notice < 200; ++notice) {
        notifications.Tell([&] {
          if (ended) {
            ++late;
          }
        });
      }
    });
    std::promise<void> done;
    // Stop() blocks on the signaling thread like BlockingCall does.
    post([&] {
      notifications.End();
      ended = true;
      done.set_value();
    });
    done.get_future().wait();
    capture.join();
    std::promise<void> drained;
    post([&] { drained.set_value(); });
    drained.get_future().wait();
    if (late) {
      expect(false, __func__, ("told after the end in round " + std::to_string(round)).c_str());
      break;
    }
  }
  {
    std::lock_guard<std::mutex> held(lock);
    quit = true;
  }
  woken.notify_one();
  observer_thread.join();
}

}  // namespace

int main() {
  TellsNothingBeforeACaptureBegins();
  TellsWhatACaptureFoundInOrder();
  TellsNothingOfACaptureThatEndedBeforeItsNoticesRan();
  EndsAmongTheNotices();
  KeepsTheNoticesOfACaptureFromTheNextOne();
  EndsOnlyOnTheObserversThread();
  TellsOnlyOnTheObserversThread();
  TellsNothingAfterTheEndWithThreads();
  if (failures) {
    std::printf("%d failed\n", failures);
    return 1;
  }
  std::printf("all passed\n");
  return 0;
}
