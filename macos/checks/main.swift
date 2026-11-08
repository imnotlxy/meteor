// Checks for the runner's Flutter-free logic, which `flutter test` cannot run.
// On a Mac, from macos:
//   swiftc Runner/CallAlerting.swift checks/main.swift \
//     -o /tmp/meteor-runner-checks && /tmp/meteor-runner-checks
import Cocoa
import UserNotifications

var failures = 0

func check(_ name: String, _ condition: Bool) {
  if !condition {
    failures += 1
    print("FAIL \(name)")
  }
}

final class FakeApplication: AttentionRequesting {
  var isActive = false
  var nextRequest = 1
  var requests: [(Int, NSApplication.RequestUserAttentionType)] = []
  var cancelled: [Int] = []

  func requestUserAttention(_ requestType: NSApplication.RequestUserAttentionType) -> Int {
    let request = nextRequest
    nextRequest += 1
    requests.append((request, requestType))
    return request
  }

  func cancelUserAttentionRequest(_ request: Int) {
    cancelled.append(request)
  }
}

do {
  let application = FakeApplication()
  let attention = CallAttention(application: application)
  attention.request()
  check("a call asks for critical attention", application.requests.map(\.1) == [.criticalRequest])
  attention.request()
  check("a second call adds no request", application.requests.count == 1)
  attention.clear()
  check("clearing cancels the request", application.cancelled == [1])
  attention.clear()
  check("clearing twice cancels once", application.cancelled == [1])
  attention.request()
  check("a later call asks anew", application.requests.count == 2)
}

do {
  let application = FakeApplication()
  application.isActive = true
  let attention = CallAttention(application: application)
  attention.request()
  check("the app in front asks for nothing", application.requests.isEmpty)
  attention.clear()
  check("and cancels nothing", application.cancelled.isEmpty)
}

do {
  let application = FakeApplication()
  let attention = CallAttention(application: application)
  attention.request()
  attention.applicationDidBecomeActive()
  attention.clear()
  check("a request the activation ended is not cancelled", application.cancelled.isEmpty)
  application.isActive = false
  attention.request()
  check("after an activation a call asks anew", application.requests.count == 2)
}

do {
  let category = CallNotificationCategory.make(answer: "Answer", decline: "Decline")
  check("the category has its identifier", category.identifier == "meteor.incoming_call")
  check(
    "answer comes before decline",
    category.actions.map(\.identifier) == ["call.answer", "call.decline"]
  )
  check("answering brings the app forward", category.actions[0].options.contains(.foreground))
  check("declining does not", !category.actions[1].options.contains(.foreground))
  check("declining is destructive", category.actions[1].options.contains(.destructive))
  check("labels are the given ones", category.actions.map(\.title) == ["Answer", "Decline"])

  let other = UNNotificationCategory(
    identifier: "other", actions: [], intentIdentifiers: [], options: []
  )
  let older = CallNotificationCategory.make(answer: "Old", decline: "Old")
  let replaced = CallNotificationCategory.replacing(in: [other, older], with: category)
  check("other categories stay", replaced.contains { $0.identifier == "other" })
  check(
    "the call's category is replaced",
    replaced.filter { $0.identifier == category.identifier }.map { $0.actions[0].title } == ["Answer"]
  )
}

do {
  let delivered = [
    DeliveredNotification(identifier: "a", userInfo: ["event_id": "$ring", "room_id": "!r"]),
    DeliveredNotification(identifier: "b", userInfo: ["event_id": "$message", "room_id": "!r"]),
    DeliveredNotification(identifier: "c", userInfo: ["payload": "{}"]),
  ]
  check(
    "only the pushes of the event are found",
    EventPushes.identifiers(in: delivered, eventId: "$ring") == ["a"]
  )
}

print(failures == 0 ? "all checks passed" : "\(failures) failed")
exit(failures == 0 ? 0 : 1)
