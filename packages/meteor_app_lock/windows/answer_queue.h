#ifndef METEOR_APP_LOCK_ANSWER_QUEUE_H_
#define METEOR_APP_LOCK_ANSWER_QUEUE_H_

#include <cstdint>
#include <map>
#include <mutex>
#include <utility>
#include <vector>

namespace meteor_app_lock {

enum class RequestKind { kAvailability, kAuthentication };

enum class Answer {
  kNoBiometrics,
  kWindowsHello,
  kSuccess,
  kCancelled,
  kFailed,
  kUnavailable,
};

inline bool Answers(RequestKind kind, Answer answer) {
  switch (answer) {
    case Answer::kNoBiometrics:
    case Answer::kWindowsHello:
      return kind == RequestKind::kAvailability;
    case Answer::kSuccess:
    case Answer::kCancelled:
    case Answer::kFailed:
    case Answer::kUnavailable:
      return kind == RequestKind::kAuthentication;
  }
  return false;
}

// What Windows Hello answered, kept in the process until the platform
// thread takes it. Windows answers on a thread of its own and the channel
// must be answered on the platform thread, which a window message wakes.
// Any process on the desktop can post that message, so it carries nothing:
// an answer exists only if the completion handler that was given the
// request put it here, for a request of that kind that is still open.
class AnswerQueue {
 public:
  using Request = std::uint64_t;

  Request Begin(RequestKind kind) {
    const std::lock_guard<std::mutex> lock(mutex_);
    const Request request = next_++;
    open_[request] = kind;
    return request;
  }

  // From any thread. False, and nothing kept, unless `request` is open, is
  // of `kind`, and `answer` is one that kind has.
  bool Complete(Request request, RequestKind kind, Answer answer) {
    const std::lock_guard<std::mutex> lock(mutex_);
    const auto found = open_.find(request);
    if (found == open_.end() || found->second != kind ||
        !Answers(kind, answer)) {
      return false;
    }
    open_.erase(found);
    completed_.emplace_back(request, answer);
    return true;
  }

  std::vector<std::pair<Request, Answer>> TakeCompleted() {
    const std::lock_guard<std::mutex> lock(mutex_);
    return std::exchange(completed_, {});
  }

 private:
  std::mutex mutex_;
  Request next_ = 1;
  std::map<Request, RequestKind> open_;
  std::vector<std::pair<Request, Answer>> completed_;
};

}  // namespace meteor_app_lock

#endif  // METEOR_APP_LOCK_ANSWER_QUEUE_H_
