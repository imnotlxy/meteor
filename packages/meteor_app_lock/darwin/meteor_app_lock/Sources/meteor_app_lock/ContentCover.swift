/// Whether the app's windows are covered. iOS takes the app switcher's
/// picture after the app stops being active, and when the app comes back it
/// shows what Flutter drew last until Flutter draws again, which is what the
/// app showed before it was locked. So the cover goes on when the app stops
/// being active, and comes off only when Flutter says that what it has drawn
/// since may be seen. Flutter says so some frames after the app came back, by
/// when the app may have left and come back once more, so every covering has
/// a number and only the latest one's comes off.
struct ContentCover {
  private(set) var isCovering = false
  private var isActive = true
  private var covering = 0

  var isEnabled = false {
    didSet {
      if !isEnabled { isCovering = false }
    }
  }

  /// The number of the covering this began, for Flutter to say back.
  mutating func resignedActive() -> Int? {
    isActive = false
    guard isEnabled else { return nil }
    isCovering = true
    covering += 1
    return covering
  }

  mutating func becameActive() {
    isActive = true
  }

  /// Flutter said so while not active: it has not drawn for this return yet.
  mutating func showContent(covering: Int?) {
    if isActive && covering == self.covering { isCovering = false }
  }
}
