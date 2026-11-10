import AppKit
import FlutterMacOS

/// The share sheet's page of Meteor: the Flutter sheet that picks a chat and
/// sends, on an engine of its own which ends with the share.
///
/// The sandbox lets an extension load the app's `hub.framework` only while
/// the process starts, not when Dart asks for it, so the extension links it
/// through `macos/hub.tbd`, the framework itself being bundled after the extension
/// is linked.
final class ShareViewController: NSViewController {
  private var engine: FlutterEngine?
  private var host: ShareExtensionHost?

  override func loadView() {
    view = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 560))
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    // The engine looks for the Dart code next to the executable's own
    // frameworks only when it is the app, so it is told where it is.
    let dartCode = Bundle.main.privateFrameworksURL.flatMap {
      Bundle(url: $0.appendingPathComponent("App.framework"))
    }
    let engine = FlutterEngine(
      name: "cc.lxy.meteor.share",
      project: FlutterDartProject(precompiledDartBundle: dartCode),
      allowHeadlessExecution: true)
    engine.run(withEntrypoint: ShareExtensionHost.dartEntrypoint)
    self.engine = engine
    host = ShareExtensionHost(
      messenger: engine.binaryMessenger,
      context: extensionContext,
      onFinished: { [weak self] in
        // The system may keep the process for the next share.
        self?.engine?.shutDownEngine()
        self?.engine = nil
      })
  }

  /// Flutter gets its view only now: before the sheet is on screen no display
  /// link paces the engine, which then draws every frame asked for at once,
  /// each on a new surface, tens of megabytes while something moves.
  override func viewDidAppear() {
    super.viewDidAppear()
    guard let engine, children.isEmpty else {
      return
    }
    let flutter = FlutterViewController(engine: engine, nibName: nil, bundle: nil)
    addChild(flutter)
    flutter.view.frame = view.bounds
    flutter.view.autoresizingMask = [.width, .height]
    view.addSubview(flutter.view)
  }
}
