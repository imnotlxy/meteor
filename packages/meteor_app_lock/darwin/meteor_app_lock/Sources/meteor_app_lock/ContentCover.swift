/// Whether the app's windows are covered. iOS takes the app switcher's
/// picture after the app stops being active, and when the app comes back it
/// shows what Flutter drew last until Flutter draws again, which is what the
/// app showed before it was locked. So the cover goes on when the app stops
/// being active, and comes off only when Flutter says that what it has drawn
/// since may be seen.
struct ContentCover {
  private(set) var isCovering = false
  private var isActive = true

  var isEnabled = false {
    didSet {
      if !isEnabled { isCovering = false }
    }
  }

  mutating func resignedActive() {
    isActive = false
    if isEnabled { isCovering = true }
  }

  mutating func becameActive() {
    isActive = true
  }

  /// Flutter said so while not active: it has not drawn for this return yet.
  mutating func showContent() {
    if isActive { isCovering = false }
  }
}
