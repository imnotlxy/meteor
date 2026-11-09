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

func panelArguments(avatar: Data? = nil) -> [String: Any] {
  [
    "accountId": "@me:x",
    "roomId": "!room:x",
    "callId": "$ring",
    "title": "Bob",
    "subtitle": "Incoming voice call",
    "initial": "B",
    "avatar": avatar as Any,
    "answer": "Answer",
    "decline": "Decline",
    "dark": true,
    "colors": [
      "background": NSNumber(value: UInt32(0xFF10_2030)),
      "outline": NSNumber(value: UInt32(0xFF40_5060)),
      "title": NSNumber(value: UInt32(0xFFFF_FFFF)),
      "subtitle": NSNumber(value: UInt32(0xFFCC_CCCC)),
      "avatarBackground": NSNumber(value: UInt32(0xFF00_6600)),
      "avatarForeground": NSNumber(value: UInt32(0xFFEE_FFEE)),
      "answerBackground": NSNumber(value: UInt32(0xFF00_8800)),
      "answerForeground": NSNumber(value: UInt32(0xFF00_0000)),
      "declineBackground": NSNumber(value: UInt32(0xFFBA_1A1A)),
      "declineForeground": NSNumber(value: UInt32(0x80FF_FFFF)),
    ],
  ]
}

do {
  let content = CallPanelContent(arguments: panelArguments())
  check("the panel's content is read", content != nil)
  if let content {
    check("with its call", content.call == .init(accountId: "@me:x", roomId: "!room:x", callId: "$ring"))
    check("and its words", [content.title, content.subtitle, content.answer, content.decline] == ["Bob", "Incoming voice call", "Answer", "Decline"])
    check("and the theme's brightness", content.dark)
    let red = content.colors.declineBackground
    check(
      "colors are Flutter's ARGB in sRGB",
      red.colorSpace == .sRGB && abs(red.redComponent - 0xBA / 255.0) < 0.001
        && abs(red.greenComponent - 0x1A / 255.0) < 0.001 && red.alphaComponent == 1
    )
    check("with their alpha", abs(content.colors.declineForeground.alphaComponent - 0x80 / 255.0) < 0.001)

    let view = CallPanelView(content: content)
    var pressed: [String] = []
    view.onAnswer = { pressed.append("answer") }
    view.onDecline = { pressed.append("decline") }
    view.declineButton.performClick(nil)
    view.answerButton.performClick(nil)
    check("its buttons are told apart", pressed == ["decline", "answer"])
    check("its buttons take the first click", view.answerButton.acceptsFirstMouse(for: nil))
    check("its words are shown", view.titleLabel.stringValue == "Bob" && view.subtitleLabel.stringValue == "Incoming voice call")
    check("without a picture, the initial stands in", !view.avatarView.showsPicture)
    check("text is never italic", !(view.titleLabel.font?.fontDescriptor.symbolicTraits.contains(.italic) ?? true))
  }
  var missingColor = panelArguments()
  var colors = missingColor["colors"] as! [String: Any]
  colors.removeValue(forKey: "answerBackground")
  missingColor["colors"] = colors
  check("content without a color is refused", CallPanelContent(arguments: missingColor) == nil)
}

do {
  let picture = NSImage(size: NSSize(width: 4, height: 4))
  picture.lockFocus()
  NSColor.red.setFill()
  NSRect(x: 0, y: 0, width: 4, height: 4).fill()
  picture.unlockFocus()
  let png = NSBitmapImageRep(data: picture.tiffRepresentation!)!.representation(using: .png, properties: [:])!
  let content = CallPanelContent(arguments: panelArguments(avatar: png))!
  check("a picture is shown", CallPanelView(content: content).avatarView.showsPicture)
}

do {
  let screen = NSRect(x: 0, y: 0, width: 1920, height: 1050)
  let frame = CallPanelPlacement.frame(size: NSSize(width: CallPanelPlacement.width, height: 72), in: screen)
  check("the panel sits in the middle", frame.midX == screen.midX)
  check("at the top", frame.maxY == screen.maxY - CallPanelPlacement.margin)
  let narrow = NSRect(x: 100, y: 0, width: 300, height: 600)
  let narrowFrame = CallPanelPlacement.frame(size: NSSize(width: 420, height: 72), in: narrow)
  check("and fits a narrow screen", narrowFrame.minX >= narrow.minX + CallPanelPlacement.margin - 0.5 && narrowFrame.maxX <= narrow.maxX - CallPanelPlacement.margin + 0.5)

  let dragged = NSRect(x: 300, y: 500, width: CallPanelPlacement.width, height: 72)
  let grown = CallPanelPlacement.frame(keeping: dragged, size: NSSize(width: CallPanelPlacement.width, height: 90), in: screen)
  check("a new content keeps where the panel was dragged to", grown.minX == 300 && grown.maxY == dragged.maxY && grown.height == 90)
  let squeezed = CallPanelPlacement.frame(keeping: dragged, size: NSSize(width: CallPanelPlacement.width, height: 72), in: narrow)
  check(
    "as far as a screen that changed keeps all of it in view",
    squeezed.width <= narrow.width - 2 * CallPanelPlacement.margin && squeezed.minX >= narrow.minX && squeezed.maxX <= narrow.maxX
      && squeezed.minY >= narrow.minY && squeezed.maxY <= narrow.maxY
  )
}

do {
  let panel = CallPanelWindow()
  check("the panel does not activate the app", panel.styleMask.contains(.nonactivatingPanel))
  check("is borderless", !panel.styleMask.contains(.titled))
  check("floats over other windows", panel.level == .floating)
  check(
    "is on every space and over full-screen apps",
    panel.collectionBehavior.contains(.canJoinAllSpaces) && panel.collectionBehavior.contains(.fullScreenAuxiliary)
  )
  check("does not activate the app when spaces switch", panel.collectionBehavior.contains(.stationary))
  check("stays while the app is not active", !panel.hidesOnDeactivate)
  check("never takes the keyboard", !panel.canBecomeKey)
}

do {
  let controller = CallPanelController()
  var pressed: [CallPanelContent.Call] = []
  controller.onAnswer = { pressed.append($0) }
  controller.show(CallPanelContent(arguments: panelArguments())!, on: nil)
  check("shown", controller.isShown)
  controller.contentView?.answerButton.performClick(nil)
  check("answering names the call", pressed.map(\.callId) == ["$ring"])
  controller.close()
  check("closed", !controller.isShown)
}

do {
  let controller = CallPanelController()
  // Narrower than the panel, wider than its buttons.
  var screen = NSRect(x: 0, y: 0, width: 400, height: 600)
  controller.visibleFrame = { _, _ in screen }
  func fits() -> Bool {
    let frame = controller.frame
    return frame.width <= screen.width - 2 * CallPanelPlacement.margin + 0.5 && frame.minX >= screen.minX - 0.5
      && frame.maxX <= screen.maxX + 0.5 && frame.minY >= screen.minY - 0.5 && frame.maxY <= screen.maxY + 0.5
  }
  controller.show(CallPanelContent(arguments: panelArguments())!, on: nil)
  check("the panel fits a narrow screen", fits())
  controller.show(CallPanelContent(arguments: panelArguments(avatar: Data([1])))!, on: nil)
  check("and still does with a new content", fits())
  screen = NSRect(x: 2000, y: 100, width: 380, height: 400)
  controller.show(CallPanelContent(arguments: panelArguments())!, on: nil)
  check("and once its screen changed", fits())
  controller.close()
}

print(failures == 0 ? "all checks passed" : "\(failures) failed")
exit(failures == 0 ? 0 : 1)
