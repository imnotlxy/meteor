#if os(iOS)
import UIKit

/// Finds what a system dialog or the camera is presented over. A plugin has
/// no hold on the app delegate's window, so the key window is looked up the
/// way the app delegate did: its own window first, then the connected
/// scenes'.
public enum PresentingViewController {
  public static func top() -> UIViewController? {
    topViewController(from: activeWindow()?.rootViewController)
  }

  private static func activeWindow() -> UIWindow? {
    let appWindow = UIApplication.shared.delegate?.window ?? nil
    if let appWindow, appWindow.isKeyWindow {
      return appWindow
    }
    for scene in UIApplication.shared.connectedScenes {
      guard let windowScene = scene as? UIWindowScene else {
        continue
      }
      if let keyWindow = windowScene.windows.first(where: { $0.isKeyWindow }) {
        return keyWindow
      }
    }
    return appWindow
  }

  private static func topViewController(from root: UIViewController?) -> UIViewController? {
    if let presented = root?.presentedViewController {
      return topViewController(from: presented)
    }
    if let navigation = root as? UINavigationController {
      return topViewController(from: navigation.visibleViewController)
    }
    if let tabs = root as? UITabBarController {
      return topViewController(from: tabs.selectedViewController)
    }
    return root
  }
}
#endif
