// Host app of the test camera extension and its command line: installs or
// removes the extension, and tells it what to show. See docs/testing.md.

import Foundation
import SystemExtensions

let usage = """
    usage: MeteorTestCamera install | uninstall
           MeteorTestCamera status | state
           MeteorTestCamera show [--image FILE | --pattern] [--size WIDTHxHEIGHT]
                                 [--animate | --still] [--wait-frame] [--timeout SECONDS] [--id ID]
           MeteorTestCamera disconnect [--timeout SECONDS] [--id ID]
           MeteorTestCamera connect [--wait-frame] [--timeout SECONDS] [--id ID]
           MeteorTestCamera wait --streaming | --idle [--timeout SECONDS]
           MeteorTestCamera capture --report FILE

    Exit status 3: another command changed the camera before this one took effect.
    """

func fail(_ message: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data("MeteorTestCamera: \(message)\n".utf8))
    exit(code)
}

func printJSON<T: Encodable>(_ value: T) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    if let data = try? encoder.encode(value) {
        print(String(decoding: data, as: UTF8.self))
    }
}

final class ExtensionRequest: NSObject, OSSystemExtensionRequestDelegate {
    static let identifier = (Bundle.main.bundleIdentifier ?? "cc.lxy.meteor.testcamera") + ".extension"
    private var keep: ExtensionRequest?

    func submit(activate: Bool) {
        keep = self
        let request = activate
            ? OSSystemExtensionRequest.activationRequest(forExtensionWithIdentifier: Self.identifier, queue: .main)
            : OSSystemExtensionRequest.deactivationRequest(forExtensionWithIdentifier: Self.identifier, queue: .main)
        request.delegate = self
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    func request(_ request: OSSystemExtensionRequest, actionForReplacingExtension existing: OSSystemExtensionProperties,
                 withExtension replacement: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction {
        print("replacing \(existing.bundleShortVersion) (\(existing.bundleVersion)) with \(replacement.bundleShortVersion) (\(replacement.bundleVersion))")
        return .replace
    }

    func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        // The request stays pending in the system after this process exits.
        print("waiting for approval in System Settings > General > Login Items & Extensions > Camera Extensions")
        exit(75)
    }

    func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        print(result == .completed ? "done" : "done, takes effect after a restart")
        exit(0)
    }

    func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        if case OSSystemExtensionError.authorizationRequired = error {
            fail("an administrator has to confirm this; run it from a Terminal on the desktop")
        }
        let error = error as NSError
        fail("request failed: \(error.domain) \(error.code): \(error.localizedDescription)")
    }
}

struct Options {
    var command = TestCameraCommand(id: UUID().uuidString)
    var waitForFrame = false
    var timeout: TimeInterval = 30

    init(_ arguments: ArraySlice<String>, allowPicture: Bool) {
        var rest = arguments
        func value(_ flag: String) -> String {
            guard let next = rest.popFirst() else { fail("\(flag) needs a value\n\(usage)") }
            return next
        }
        while let flag = rest.popFirst() {
            switch flag {
            case "--image" where allowPicture:
                let path = value(flag)
                guard let data = FileManager.default.contents(atPath: path) else { fail("cannot read \(path)") }
                command.image = data.base64EncodedString()
            case "--pattern" where allowPicture:
                command.image = ""
            case "--size" where allowPicture:
                let parts = value(flag).lowercased().split(separator: "x").compactMap { Int($0) }
                guard parts.count == 2 else { fail("--size takes WIDTHxHEIGHT, e.g. 1280x720 or 720x1280") }
                command.width = parts[0]
                command.height = parts[1]
            case "--animate" where allowPicture:
                command.animate = true
            case "--still" where allowPicture:
                command.animate = false
            case "--id":
                command.id = value(flag)
            case "--wait-frame":
                waitForFrame = true
            case "--timeout":
                guard let seconds = TimeInterval(value(flag)), seconds > 0 else { fail("--timeout takes seconds") }
                timeout = seconds
            default:
                fail("unknown option \(flag)\n\(usage)")
            }
        }
    }
}

func control(_ timeout: TimeInterval) -> CameraControl {
    do {
        return try CameraControl(timeout: timeout)
    } catch {
        fail(String(describing: error))
    }
}

func run(_ body: () throws -> Void) {
    do {
        try body()
    } catch let error as ControlError {
        if case .superseded = error { fail(String(describing: error), code: 3) }
        fail(String(describing: error))
    } catch {
        fail(String(describing: error))
    }
}

let arguments = CommandLine.arguments.dropFirst()
switch arguments.first {
case "install":
    ExtensionRequest().submit(activate: true)
    dispatchMain()
case "uninstall":
    ExtensionRequest().submit(activate: false)
    dispatchMain()
case "status":
    let camera = control(30)
    run {
        printJSON(try camera.state())
        print("devices: \(try camera.deviceUIDs().joined(separator: " "))")
    }
case "state":
    let camera = control(30)
    run { print(try camera.stateText()) }
case "show":
    var options = Options(arguments.dropFirst(), allowPicture: true)
    options.command.connected = true
    let camera = control(options.timeout)
    run { printJSON(try camera.send(options.command, waitForFrame: options.waitForFrame)) }
case "connect", "disconnect":
    var options = Options(arguments.dropFirst(), allowPicture: false)
    options.command.connected = arguments.first == "connect"
    if !options.command.connected! && options.waitForFrame { fail("a disconnected camera sends no frames") }
    let camera = control(options.timeout)
    run { printJSON(try camera.send(options.command, waitForFrame: options.waitForFrame)) }
case "wait":
    var rest = arguments.dropFirst()
    var streaming: Bool?
    var timeout: TimeInterval = 30
    while let flag = rest.popFirst() {
        switch flag {
        case "--streaming": streaming = true
        case "--idle": streaming = false
        case "--timeout":
            guard let value = rest.popFirst().flatMap(TimeInterval.init), value > 0 else { fail("--timeout takes seconds") }
            timeout = value
        default: fail("unknown option \(flag)\n\(usage)", code: 64)
        }
    }
    guard let streaming else { fail(usage, code: 64) }
    let camera = control(timeout)
    run { printJSON(try camera.waitForStreaming(streaming)) }
case "capture":
    let rest = Array(arguments.dropFirst())
    guard rest.count == 2, rest[0] == "--report" else { fail(usage, code: 64) }
    CaptureClient(reportPath: rest[1]).run()
default:
    fail(usage, code: 64)
}
