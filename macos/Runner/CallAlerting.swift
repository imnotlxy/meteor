import Cocoa
import UserNotifications

// What the app does on its own for a call ringing, apart from Flutter so that
// `macos/checks` can run it: the Dock icon asking for attention, the
// notification category with the call's buttons, and finding the pushes of a
// call that the notification service extension showed.

/// What asking for the user's attention takes of `NSApplication`.
protocol AttentionRequesting: AnyObject {
  var isActive: Bool { get }
  func requestUserAttention(_ requestType: NSApplication.RequestUserAttentionType) -> Int
  func cancelUserAttentionRequest(_ request: Int)
}

extension NSApplication: AttentionRequesting {}

/// The Dock icon bouncing while a call rings and the app is not in front.
///
/// A critical request bounces until it is cancelled or the app is activated,
/// so it can be taken back once the call stops ringing. Bringing the window
/// forward could not be, and takes the keyboard from whatever the user is
/// typing into, which apps on the Mac leave to the user.
final class CallAttention {
  private let application: AttentionRequesting
  private var pendingRequest: Int?

  init(application: AttentionRequesting) {
    self.application = application
  }

  func request() {
    guard pendingRequest == nil, !application.isActive else {
      return
    }
    pendingRequest = application.requestUserAttention(.criticalRequest)
  }

  func clear() {
    if let pendingRequest {
      application.cancelUserAttentionRequest(pendingRequest)
    }
    pendingRequest = nil
  }

  /// The system ends the request itself once the app is activated, after
  /// which another call may ask anew.
  func applicationDidBecomeActive() {
    pendingRequest = nil
  }
}

/// The category of the notifications of ringing calls, with the buttons to
/// answer and to decline. `lib/services/darwin_call_notifications.dart`
/// names the same identifiers.
enum CallNotificationCategory {
  static let identifier = "meteor.incoming_call"
  static let answerAction = "call.answer"
  static let declineAction = "call.decline"

  static func make(answer: String, decline: String) -> UNNotificationCategory {
    UNNotificationCategory(
      identifier: identifier,
      actions: [
        // Answering goes on in the app's window, which the system brings up.
        UNNotificationAction(identifier: answerAction, title: answer, options: [.foreground]),
        UNNotificationAction(identifier: declineAction, title: decline, options: [.destructive]),
      ],
      intentIdentifiers: [],
      options: []
    )
  }

  /// The center keeps one set of categories for the whole app, which other
  /// categories may be part of.
  static func replacing(
    in categories: Set<UNNotificationCategory>,
    with category: UNNotificationCategory
  ) -> Set<UNNotificationCategory> {
    categories.filter { $0.identifier != category.identifier }.union([category])
  }
}

/// A delivered notification, as far as finding the pushes of an event goes.
struct DeliveredNotification {
  let identifier: String
  let userInfo: [AnyHashable: Any]
}

enum EventPushes {
  /// The pushes the gateway sent for [eventId], which name it in `event_id`.
  static func identifiers(in delivered: [DeliveredNotification], eventId: String) -> [String] {
    delivered
      .filter { $0.userInfo["event_id"] as? String == eventId }
      .map(\.identifier)
  }
}

/// What the panel of a ringing call shows, as `lib/services/call/call_panel.dart`
/// sends it, with the picture as `Data`: the words and colors are the app's,
/// so that it follows the app's language and theme.
struct CallPanelContent: Equatable {
  struct Call: Equatable {
    let accountId: String?
    let roomId: String
    let callId: String

    var arguments: [String: Any?] {
      ["accountId": accountId, "roomId": roomId, "callId": callId]
    }
  }

  struct Colors: Equatable {
    let background: NSColor
    let outline: NSColor
    let title: NSColor
    let subtitle: NSColor
    let avatarBackground: NSColor
    let avatarForeground: NSColor
    let answerBackground: NSColor
    let answerForeground: NSColor
    let declineBackground: NSColor
    let declineForeground: NSColor
  }

  let call: Call
  let title: String
  let subtitle: String
  let initial: String
  let avatar: Data?
  let answer: String
  let decline: String
  let dark: Bool
  let colors: Colors

  init?(arguments: [String: Any]) {
    guard
      let roomId = arguments["roomId"] as? String,
      let callId = arguments["callId"] as? String,
      let title = arguments["title"] as? String,
      let subtitle = arguments["subtitle"] as? String,
      let initial = arguments["initial"] as? String,
      let answer = arguments["answer"] as? String,
      let decline = arguments["decline"] as? String,
      let colors = arguments["colors"] as? [String: Any]
    else {
      return nil
    }
    func color(_ name: String) -> NSColor? {
      (colors[name] as? NSNumber).map { Self.color(argb: $0.uint32Value) }
    }
    guard
      let background = color("background"),
      let outline = color("outline"),
      let titleColor = color("title"),
      let subtitleColor = color("subtitle"),
      let avatarBackground = color("avatarBackground"),
      let avatarForeground = color("avatarForeground"),
      let answerBackground = color("answerBackground"),
      let answerForeground = color("answerForeground"),
      let declineBackground = color("declineBackground"),
      let declineForeground = color("declineForeground")
    else {
      return nil
    }
    self.call = Call(accountId: arguments["accountId"] as? String, roomId: roomId, callId: callId)
    self.title = title
    self.subtitle = subtitle
    self.initial = initial
    self.avatar = arguments["avatar"] as? Data
    self.answer = answer
    self.decline = decline
    self.dark = arguments["dark"] as? Bool ?? false
    self.colors = Colors(
      background: background,
      outline: outline,
      title: titleColor,
      subtitle: subtitleColor,
      avatarBackground: avatarBackground,
      avatarForeground: avatarForeground,
      answerBackground: answerBackground,
      answerForeground: answerForeground,
      declineBackground: declineBackground,
      declineForeground: declineForeground
    )
  }

  /// Flutter's `Color.toARGB32()`, in sRGB as Flutter draws it.
  static func color(argb: UInt32) -> NSColor {
    NSColor(
      srgbRed: CGFloat((argb >> 16) & 0xFF) / 255,
      green: CGFloat((argb >> 8) & 0xFF) / 255,
      blue: CGFloat(argb & 0xFF) / 255,
      alpha: CGFloat((argb >> 24) & 0xFF) / 255
    )
  }
}

/// Where the panel goes: at the top of the screen, in the middle. The
/// notification of the call comes in at the top right, which the panel
/// would cover, and the middle of the top edge is where the eye goes from
/// the menu bar without the panel sitting on what the user works on.
enum CallPanelPlacement {
  static let margin: CGFloat = 12
  static let width: CGFloat = 480

  /// As wide as the panel gets on a screen showing [visibleFrame].
  static func width(in visibleFrame: NSRect) -> CGFloat {
    min(width, visibleFrame.width - 2 * margin)
  }

  static func frame(size: NSSize, in visibleFrame: NSRect) -> NSRect {
    let width = min(size.width, width(in: visibleFrame))
    return NSRect(
      x: (visibleFrame.midX - width / 2).rounded(),
      y: visibleFrame.maxY - margin - size.height,
      width: width,
      height: size.height
    )
  }

  /// Where a panel at [current] goes as it takes [size]: its top left
  /// corner stays, which the user may have dragged it by, as far as the
  /// screen, which may have changed since, keeps all of it in view.
  static func frame(keeping current: NSRect, size: NSSize, in visibleFrame: NSRect) -> NSRect {
    let width = min(size.width, width(in: visibleFrame))
    let x = min(max(current.minX, visibleFrame.minX), visibleFrame.maxX - width)
    let y = min(max(current.maxY - size.height, visibleFrame.minY), visibleFrame.maxY - size.height)
    return NSRect(x: x.rounded(), y: y, width: width, height: size.height)
  }
}

/// The panel of a ringing call, which stays over every window, on every
/// space and over full-screen apps, without taking the keyboard from the
/// app the user types in: the system takes the call's notification away
/// after a few seconds, while the call goes on ringing.
final class CallPanelController {
  var onAnswer: ((CallPanelContent.Call) -> Void)?
  var onDecline: ((CallPanelContent.Call) -> Void)?

  private(set) var content: CallPanelContent?
  private(set) var contentView: CallPanelView?
  private lazy var panel = CallPanelWindow()

  var isShown: Bool { content != nil }
  var frame: NSRect { panel.frame }

  /// The visible frame of the screen the panel is on, or for a panel not
  /// up yet of the screen asked for; checks stand in for the displays.
  var visibleFrame: (_ panelScreen: NSScreen?, _ asked: NSScreen?) -> NSRect? = { panelScreen, asked in
    (panelScreen ?? asked ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
  }

  func show(_ content: CallPanelContent, on screen: NSScreen?) {
    let wasShown = self.content != nil
    self.content = content
    let view = CallPanelView(content: content)
    view.onAnswer = { [weak self] in
      if let call = self?.content?.call { self?.onAnswer?(call) }
    }
    view.onDecline = { [weak self] in
      if let call = self?.content?.call { self?.onDecline?(call) }
    }
    contentView = view
    panel.appearance = NSAppearance(named: content.dark ? .darkAqua : .aqua)
    panel.contentView = view
    if let visibleFrame = visibleFrame(wasShown ? panel.screen : nil, screen) {
      let size = view.fittingSize(width: CallPanelPlacement.width(in: visibleFrame))
      panel.setFrame(
        wasShown
          ? CallPanelPlacement.frame(keeping: panel.frame, size: size, in: visibleFrame)
          : CallPanelPlacement.frame(size: size, in: visibleFrame),
        display: true
      )
    }
    // Brings it up without activating the app, unlike `makeKeyAndOrderFront`.
    panel.orderFrontRegardless()
  }

  func close() {
    content = nil
    contentView = nil
    panel.orderOut(nil)
  }
}

final class CallPanelWindow: NSPanel {
  init() {
    super.init(
      contentRect: .zero,
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered,
      defer: true
    )
    isFloatingPanel = true
    // Over the windows of every app, as the panels of other apps that float
    // are; the levels above it belong to the menu bar and the system's own
    // alerts, which a call should not cover.
    level = .floating
    // Without `.stationary`, macOS activates the app of a panel that is on
    // every space when the user switches spaces, which takes them away from
    // the app they were in.
    collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    // A panel hides when its app is not active, which is when it matters most.
    hidesOnDeactivate = false
    isReleasedWhenClosed = false
    isMovableByWindowBackground = true
    isOpaque = false
    backgroundColor = .clear
    hasShadow = true
    animationBehavior = .alertPanel
  }

  // Keeps the keyboard with whatever the user types in.
  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }
}

/// The caller's picture, name and call, and the buttons to decline and to
/// answer, in one row.
final class CallPanelView: NSView {
  var onAnswer: (() -> Void)?
  var onDecline: (() -> Void)?

  let titleLabel: NSTextField
  let subtitleLabel: NSTextField
  let answerButton: CallPanelButton
  let declineButton: CallPanelButton
  let avatarView: CallPanelAvatarView
  private let row: NSStackView

  static let cornerRadius: CGFloat = 18

  init(content: CallPanelContent) {
    let colors = content.colors
    titleLabel = Self.label(content.title, size: 14, weight: .semibold, color: colors.title)
    subtitleLabel = Self.label(content.subtitle, size: 12, weight: .regular, color: colors.subtitle)
    declineButton = CallPanelButton(
      title: content.decline,
      symbol: "phone.down.fill",
      background: colors.declineBackground,
      foreground: colors.declineForeground
    )
    answerButton = CallPanelButton(
      title: content.answer,
      symbol: "phone.fill",
      background: colors.answerBackground,
      foreground: colors.answerForeground
    )
    avatarView = CallPanelAvatarView(content: content, diameter: 44)

    let text = NSStackView(views: [titleLabel, subtitleLabel])
    text.orientation = .vertical
    text.alignment = .leading
    text.spacing = 2
    text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    text.setContentHuggingPriority(.defaultLow, for: .horizontal)

    row = NSStackView(views: [avatarView, text, declineButton, answerButton])
    row.orientation = .horizontal
    // The name and the call take whatever room the buttons leave.
    row.distribution = .fill
    row.alignment = .centerY
    row.spacing = 10
    row.setCustomSpacing(12, after: avatarView)
    row.setCustomSpacing(16, after: text)
    row.edgeInsets = NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)
    row.translatesAutoresizingMaskIntoConstraints = false

    super.init(frame: .zero)
    wantsLayer = true
    layer?.backgroundColor = colors.background.cgColor
    layer?.borderColor = colors.outline.cgColor
    layer?.borderWidth = 1
    layer?.cornerRadius = Self.cornerRadius
    layer?.cornerCurve = .continuous
    addSubview(row)
    NSLayoutConstraint.activate([
      row.leadingAnchor.constraint(equalTo: leadingAnchor),
      row.trailingAnchor.constraint(equalTo: trailingAnchor),
      row.topAnchor.constraint(equalTo: topAnchor),
      row.bottomAnchor.constraint(equalTo: bottomAnchor),
    ])
    setAccessibilityElement(true)
    setAccessibilityRole(.group)
    setAccessibilityLabel("\(content.title), \(content.subtitle)")

    answerButton.target = self
    answerButton.action = #selector(answerPressed)
    declineButton.target = self
    declineButton.action = #selector(declinePressed)
  }

  required init?(coder: NSCoder) {
    nil
  }

  func fittingSize(width: CGFloat) -> NSSize {
    let constraint = widthAnchor.constraint(equalToConstant: width)
    constraint.isActive = true
    defer { constraint.isActive = false }
    layoutSubtreeIfNeeded()
    return NSSize(width: width, height: fittingSize.height)
  }

  @objc private func answerPressed() {
    onAnswer?()
  }

  @objc private func declinePressed() {
    onDecline?()
  }

  private static func label(
    _ text: String,
    size: CGFloat,
    weight: NSFont.Weight,
    color: NSColor
  ) -> NSTextField {
    let label = NSTextField(labelWithString: text)
    label.font = .systemFont(ofSize: size, weight: weight)
    label.textColor = color
    label.lineBreakMode = .byTruncatingTail
    label.maximumNumberOfLines = 1
    label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    return label
  }
}

/// A pill with an icon and a word that takes the first click, so that it
/// works without the app being activated first.
final class CallPanelButton: NSButton {
  init(title: String, symbol: String, background: NSColor, foreground: NSColor) {
    super.init(frame: .zero)
    isBordered = false
    bezelStyle = .regularSquare
    wantsLayer = true
    layer?.backgroundColor = background.cgColor
    layer?.cornerRadius = 16
    let configuration = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
    image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
      .withSymbolConfiguration(configuration)
    imagePosition = .imageLeading
    imageHugsTitle = true
    contentTintColor = foreground
    attributedTitle = NSAttributedString(
      string: " \(title)",
      attributes: [
        .foregroundColor: foreground,
        .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
      ]
    )
    setAccessibilityLabel(title)
    translatesAutoresizingMaskIntoConstraints = false
    setContentCompressionResistancePriority(.required, for: .horizontal)
    setContentHuggingPriority(.required, for: .horizontal)
    NSLayoutConstraint.activate([
      heightAnchor.constraint(equalToConstant: 32),
      widthAnchor.constraint(greaterThanOrEqualToConstant: intrinsicContentSize.width + 28),
    ])
  }

  required init?(coder: NSCoder) {
    nil
  }

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
    true
  }
}

/// The caller's picture in a circle, or the initial of their name on the
/// tone the app picks for it.
final class CallPanelAvatarView: NSView {
  let showsPicture: Bool

  init(content: CallPanelContent, diameter: CGFloat) {
    let picture = content.avatar.flatMap(NSImage.init(data:))
    showsPicture = picture != nil
    super.init(frame: NSRect(x: 0, y: 0, width: diameter, height: diameter))
    wantsLayer = true
    layer?.cornerRadius = diameter / 2
    layer?.masksToBounds = true
    if let picture {
      layer?.contents = picture
      layer?.contentsGravity = .resizeAspectFill
    } else {
      layer?.backgroundColor = content.colors.avatarBackground.cgColor
      let initial = NSTextField(labelWithString: content.initial)
      initial.font = .systemFont(ofSize: diameter * 5 / 12, weight: .semibold)
      initial.textColor = content.colors.avatarForeground
      initial.alignment = .center
      initial.translatesAutoresizingMaskIntoConstraints = false
      addSubview(initial)
      NSLayoutConstraint.activate([
        initial.centerXAnchor.constraint(equalTo: centerXAnchor),
        initial.centerYAnchor.constraint(equalTo: centerYAnchor),
      ])
    }
    translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      widthAnchor.constraint(equalToConstant: diameter),
      heightAnchor.constraint(equalToConstant: diameter),
    ])
  }

  required init?(coder: NSCoder) {
    nil
  }
}
