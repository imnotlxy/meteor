import Flutter
import UIKit

/// The share sheet's page of Meteor: the Flutter sheet that picks a chat and
/// sends, on an engine of its own which ends with the share.
final class ShareViewController: UIViewController {
  private var engine: FlutterEngine?
  private var host: ShareExtensionHost?

  override func viewDidLoad() {
    super.viewDidLoad()
    let engine = FlutterEngine(
      name: "cc.lxy.meteor.share", project: nil, allowHeadlessExecution: false)
    engine.run(withEntrypoint: ShareExtensionHost.dartEntrypoint, libraryURI: nil)
    self.engine = engine
    host = ShareExtensionHost(
      messenger: engine.binaryMessenger,
      context: extensionContext,
      onFinished: { [weak self] in
        // The system may keep the process for the next share.
        self?.engine?.destroyContext()
        self?.engine = nil
      })
    let flutter = FlutterViewController(engine: engine, nibName: nil, bundle: nil)
    addChild(flutter)
    flutter.view.frame = view.bounds
    flutter.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    view.addSubview(flutter.view)
    flutter.didMove(toParent: self)
  }
}
