import Cocoa
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate {
  /// Replaces the synthesized entry point to keep Meteor to one process per
  /// user, since two would share one crypto store. Finder, the Dock and
  /// `open` already reuse a running instance, and URLs opened through them
  /// arrive there as Apple Events, but `open -n` and running the executable
  /// directly start another process. That process must bow out before the
  /// main nib loads, because `MainFlutterWindow.awakeFromNib` starts the
  /// Flutter engine before any delegate callback runs.
  static func main() {
    if let runningInstance = otherRunningInstance() {
      bringToFront(runningInstance)
      return
    }
    _ = NSApplicationMain(CommandLine.argc, CommandLine.unsafeArgv)
  }

  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return true
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }

  private static func otherRunningInstance() -> NSRunningApplication? {
    guard let bundleIdentifier = Bundle.main.bundleIdentifier else {
      return nil
    }
    let ownProcessIdentifier = ProcessInfo.processInfo.processIdentifier
    return NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
      .first { $0.processIdentifier != ownProcessIdentifier && !$0.isTerminated }
  }

  /// Asks the system to activate the instance and stays alive until that
  /// request is decided: the window server drops activation requests from a
  /// process that has already exited, which left the window behind about
  /// half the time after `open -n`.
  private static func bringToFront(_ application: NSRunningApplication) {
    if application.isActive {
      return
    }
    var decided = false
    let workspaceCenter = NSWorkspace.shared.notificationCenter
    let observers = [
      NSWorkspace.didActivateApplicationNotification,
      NSWorkspace.didTerminateApplicationNotification,
    ].map { name in
      workspaceCenter.addObserver(forName: name, object: nil, queue: .main) { notification in
        let subject = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        if name == NSWorkspace.didActivateApplicationNotification || subject == application {
          decided = true
          // Delivering a notification doesn't end RunLoop.run(mode:before:).
          CFRunLoopStop(CFRunLoopGetMain())
        }
      }
    }
    defer {
      observers.forEach(workspaceCenter.removeObserver)
    }

    let requested: Bool
    if #available(macOS 14.0, *) {
      requested = application.activate()
    } else {
      requested = application.activate(options: .activateIgnoringOtherApps)
    }
    while requested && !decided && !application.isActive && !application.isTerminated {
      RunLoop.current.run(mode: .default, before: .distantFuture)
    }
  }
}
