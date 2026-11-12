// Checks for the Windows Hello answer queue, which needs neither Flutter nor
// Windows. `flutter test` in packages/meteor_app_lock builds and runs this
// where there is a C++ compiler; by hand, from packages/meteor_app_lock:
//   c++ -std=c++17 windows/test/answer_queue_test.cpp -o answer_queue_test
//   cl /std:c++17 /EHsc windows\test\answer_queue_test.cpp
#include "../answer_queue.h"

#include <iostream>
#include <thread>

using meteor_app_lock::Answer;
using meteor_app_lock::AnswerQueue;
using meteor_app_lock::RequestKind;

namespace {

int failures = 0;

void Check(const char* name, bool holds) {
  if (!holds) {
    ++failures;
    std::cout << "FAIL " << name << std::endl;
  }
}

}  // namespace

int main() {
  {
    AnswerQueue queue;
    const auto request = queue.Begin(RequestKind::kAuthentication);
    Check("nothing is completed before the handler says so",
          queue.TakeCompleted().empty());
    Check("the handler's answer is taken",
          queue.Complete(request, RequestKind::kAuthentication,
                         Answer::kSuccess));
    const auto completed = queue.TakeCompleted();
    Check("one answer comes out", completed.size() == 1 &&
                                      completed[0].first == request &&
                                      completed[0].second == Answer::kSuccess);
    Check("and only once", queue.TakeCompleted().empty());
  }
  {
    AnswerQueue queue;
    const auto request = queue.Begin(RequestKind::kAuthentication);
    Check("a request nobody began has no answer",
          !queue.Complete(request + 1, RequestKind::kAuthentication,
                          Answer::kSuccess));
    Check("an availability answer does not finish an authentication",
          !queue.Complete(request, RequestKind::kAvailability,
                          Answer::kWindowsHello));
    Check("an authentication is not answered with an availability",
          !queue.Complete(request, RequestKind::kAuthentication,
                          Answer::kWindowsHello));
    Check("refused answers leave nothing", queue.TakeCompleted().empty());
    Check("the request is still open for its own answer",
          queue.Complete(request, RequestKind::kAuthentication,
                         Answer::kCancelled));
    Check("a request is answered once",
          !queue.Complete(request, RequestKind::kAuthentication,
                          Answer::kSuccess));
    const auto completed = queue.TakeCompleted();
    Check("the first answer stands",
          completed.size() == 1 && completed[0].second == Answer::kCancelled);
  }
  {
    AnswerQueue queue;
    const auto availability = queue.Begin(RequestKind::kAvailability);
    const auto authentication = queue.Begin(RequestKind::kAuthentication);
    Check("requests are told apart", availability != authentication);
    Check("an availability request does not unlock",
          !queue.Complete(availability, RequestKind::kAvailability,
                          Answer::kSuccess));
    Check("an authentication's number does not serve an availability",
          !queue.Complete(authentication, RequestKind::kAvailability,
                          Answer::kWindowsHello));
    Check("availability takes its own answers",
          queue.Complete(availability, RequestKind::kAvailability,
                         Answer::kNoBiometrics));
  }
  {
    AnswerQueue queue;
    std::vector<AnswerQueue::Request> requests;
    for (int i = 0; i < 64; ++i) {
      requests.push_back(queue.Begin(RequestKind::kAuthentication));
    }
    std::vector<std::thread> threads;
    for (const auto request : requests) {
      threads.emplace_back([&queue, request] {
        queue.Complete(request, RequestKind::kAuthentication, Answer::kFailed);
      });
    }
    for (auto& thread : threads) {
      thread.join();
    }
    Check("answers from other threads all arrive",
          queue.TakeCompleted().size() == requests.size());
  }
  if (failures == 0) {
    std::cout << "answer queue: ok" << std::endl;
  }
  return failures == 0 ? 0 : 1;
}
