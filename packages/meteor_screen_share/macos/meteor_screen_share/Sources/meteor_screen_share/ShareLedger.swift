import Foundation
import ScreenCaptureKit

/// What Dart is told became of a share the user was asked for.
enum SharePick: String {
  case ready, cancelled, denied, failed
}

/// The shares Dart opened and has not closed: the one the picker asks for,
/// those the user picked a [Filter] for, and their [Capture]s. The system
/// has one picker, and does not say which question an answer is for, so
/// only the latest share is being asked for.
struct ShareLedger<Filter, Capture> {
  private var asking: Int?
  private var filters: [Int: Filter] = [:]
  private var running: [Int: Capture] = [:]

  /// Whether nothing is asked for or shared.
  var idle: Bool { asking == nil && filters.isEmpty }

  var captures: [Capture] { Array(running.values) }

  /// Asks for [share]; returns the share that is not asked for any more.
  mutating func ask(_ share: Int) -> Int? {
    defer { asking = share }
    return asking == share ? nil : asking
  }

  /// The user picked [filter]; returns the share it is for, if one is
  /// still asked for.
  mutating func pick(_ filter: Filter) -> Int? {
    guard let share = asking else { return nil }
    asking = nil
    filters[share] = filter
    return share
  }

  /// The picker went away without an answer; returns the share it asked
  /// for.
  mutating func giveUp() -> Int? {
    defer { asking = nil }
    return asking
  }

  func picked(_ share: Int) -> Filter? { filters[share] }

  /// Nothing is noted for a share closed meanwhile.
  mutating func capture(_ share: Int, with capture: Capture) {
    guard filters[share] != nil else { return }
    running[share] = capture
  }

  func capturing(_ share: Int) -> Capture? { running[share] }

  /// Forgets [share], whatever it is at; returns its capture to stop.
  mutating func close(_ share: Int) -> Capture? {
    if asking == share { asking = nil }
    filters[share] = nil
    return running.removeValue(forKey: share)
  }

  /// Forgets every share; returns the captures to stop.
  mutating func forget() -> [Capture] {
    defer { self = ShareLedger() }
    return captures
  }
}
