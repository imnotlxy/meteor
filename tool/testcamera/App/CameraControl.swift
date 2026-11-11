// Talks to the running camera extension through CoreMediaIO: finds its plug-in
// object, writes commands, reads the state, and waits on property listeners
// for the state or the device list to reach what a command asked for.

import CoreMediaIO
import Foundation

enum ControlError: Error, CustomStringConvertible {
    case extensionNotFound
    case call(String, OSStatus)
    case timedOut(String)
    case rejected(String)
    case superseded(String)
    case forgotten

    var description: String {
        switch self {
        case .extensionNotFound:
            "the camera extension is not running (not installed, not approved yet, or replaced and not restarted)"
        case let .call(what, status): "\(what) failed with status \(status)"
        case let .timedOut(what): "gave up waiting for \(what)"
        case let .rejected(reason): "the extension rejected the command: \(reason)"
        case let .superseded(id): "command \(id) changed the camera before this one took effect"
        case .forgotten: "the extension no longer keeps this command's result, too many came after it"
        }
    }
}

final class CameraControl {
    private let plugin: CMIOObjectID
    private let timeout: TimeInterval

    init(timeout: TimeInterval) throws {
        self.timeout = timeout
        guard let plugin = try Self.findPlugin() else { throw ControlError.extensionNotFound }
        self.plugin = plugin
    }

    func state() throws -> TestCameraState {
        try JSONDecoder().decode(TestCameraState.self, from: Data(stateText().utf8))
    }

    func stateText() throws -> String {
        try Self.string(of: plugin, selector: TestCamera.stateSelector)
    }

    /// A process keeps the state from the last notification it handled, and of two
    /// that follow each other closely it may end up with the older one for good. A
    /// new process reads the state from the extension, so the waits read it through one.
    func freshState() throws -> TestCameraState {
        let process = Process()
        process.executableURL = Bundle.main.executableURL
        process.arguments = ["state"]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw ControlError.call("reading the state", OSStatus(process.terminationStatus)) }
        return try JSONDecoder().decode(TestCameraState.self, from: data)
    }

    /// Returns once the extension applied the command and the device list shows
    /// the camera as the command left it; with `waitForFrame`, also once a frame
    /// with the new picture went out to a client. Throws `superseded` if another
    /// command changed the camera before that.
    @discardableResult
    func send(_ command: TestCameraCommand, waitForFrame: Bool) throws -> TestCameraState {
        let encoded = String(decoding: try JSONEncoder().encode(command), as: UTF8.self)
        let stateChanges = [(plugin, TestCamera.stateSelector)]
        let applied = try wait(for: "the extension to apply the command", on: stateChanges, before: {
            var address = Self.address(TestCamera.commandSelector)
            var value = encoded as CFString
            let status = withUnsafePointer(to: &value) {
                CMIOObjectSetPropertyData(plugin, &address, 0, nil, UInt32(MemoryLayout<CFString>.size), $0)
            }
            if status != noErr, (try? freshState().result(for: command.id)) == nil {
                throw ControlError.call("writing the command", status)
            }
        }) {
            try freshState().result(for: command.id)
        }
        if let error = applied.error { throw ControlError.rejected(error) }

        let devices = (CMIOObjectID(kCMIOObjectSystemObject), CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices))
        _ = try wait(for: "the device list to show the camera \(applied.connected ? "connected" : "disconnected")",
                     on: [devices] + stateChanges) {
            let current = try freshState()
            let result = try Self.kept(current.result(for: command.id))
            return try Self.reached(result.deviceProgress(devices: try Self.testCameraDeviceUIDs(), current: current))
        }
        guard waitForFrame else { return try freshState() }
        return try wait(for: "a frame with the new picture", on: stateChanges) {
            let current = try freshState()
            return try Self.reached(try Self.kept(current.result(for: command.id)).frameProgress) == nil ? nil : current
        }
    }

    /// Returns once frames go out, or once none do.
    func waitForStreaming(_ streaming: Bool) throws -> TestCameraState {
        try wait(for: streaming ? "an app to capture" : "all apps to stop capturing", on: [(plugin, TestCamera.stateSelector)]) {
            let current = try freshState()
            return current.streaming == streaming ? current : nil
        }
    }

    private static func kept(_ result: TestCameraResult?) throws -> TestCameraResult {
        guard let result else { throw ControlError.forgotten }
        return result
    }

    private static func reached(_ progress: CommandProgress) throws -> Bool? {
        switch progress {
        case .waiting: nil
        case .done: true
        case let .rejected(reason): throw ControlError.rejected(reason)
        case let .superseded(id): throw ControlError.superseded(id)
        }
    }

    func deviceUIDs() throws -> [String] { try Self.testCameraDeviceUIDs() }

    /// CoreMediaIO delivers property changes, and refreshes what this process
    /// knows of other objects, on the main run loop, so the wait runs it. The
    /// listeners go in before `action` and the first check, so no change is missed.
    /// The timeout only turns a hang into an error.
    private func wait<T>(for what: String, on properties: [(CMIOObjectID, CMIOObjectPropertySelector)],
                         before action: () throws -> Void = {},
                         until done: () throws -> T?) throws -> T {
        let runLoop = CFRunLoopGetMain()
        let listener: CMIOObjectPropertyListenerBlock = { _, _ in CFRunLoopStop(runLoop) }
        var registered: [(CMIOObjectID, CMIOObjectPropertyAddress)] = []
        defer {
            for (object, address) in registered {
                var address = address
                CMIOObjectRemovePropertyListenerBlock(object, &address, .main, listener)
            }
        }
        for (object, selector) in properties {
            var address = Self.address(selector)
            let status = CMIOObjectAddPropertyListenerBlock(object, &address, .main, listener)
            guard status == noErr else { throw ControlError.call("listening for changes", status) }
            registered.append((object, address))
        }
        let deadline = Date(timeIntervalSinceNow: timeout)
        let giveUp = CFRunLoopTimerCreateWithHandler(nil, deadline.timeIntervalSinceReferenceDate, 0, 0, 0) { _ in
            CFRunLoopStop(runLoop)
        }
        CFRunLoopAddTimer(runLoop, giveUp, .defaultMode)
        defer { CFRunLoopTimerInvalidate(giveUp) }
        try action()
        while true {
            if let result = try done() { return result }
            if deadline.timeIntervalSinceNow <= 0 { throw ControlError.timedOut(what) }
            CFRunLoopRunInMode(.defaultMode, deadline.timeIntervalSinceNow, false)
        }
    }

    private static func findPlugin() throws -> CMIOObjectID? {
        let owned = try objects(of: CMIOObjectID(kCMIOObjectSystemObject), selector: CMIOObjectPropertySelector(kCMIOObjectPropertyOwnedObjects))
        if let plugin = owned.first(where: hasState) { return plugin }
        // Seen from a device, in case the plug-in is not listed among the system's objects.
        for device in try objects(of: CMIOObjectID(kCMIOObjectSystemObject), selector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices)) {
            var address = address(CMIOObjectPropertySelector(kCMIOObjectPropertyOwner))
            var owner = CMIOObjectID(kCMIOObjectUnknown)
            var used: UInt32 = 0
            if CMIOObjectGetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<CMIOObjectID>.size), &used, &owner) == noErr,
               hasState(owner) {
                return owner
            }
        }
        return nil
    }

    private static func hasState(_ object: CMIOObjectID) -> Bool {
        var address = address(TestCamera.stateSelector)
        return CMIOObjectHasProperty(object, &address)
    }

    private static func testCameraDeviceUIDs() throws -> [String] {
        let prefix = String(TestCamera.deviceID(width: 0, height: 0).uuidString.dropLast(8))
        return try objects(of: CMIOObjectID(kCMIOObjectSystemObject), selector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices))
            .compactMap { try? string(of: $0, selector: CMIOObjectPropertySelector(kCMIODevicePropertyDeviceUID)) }
            .filter { $0.hasPrefix(prefix) }
            .sorted()
    }

    private static func objects(of object: CMIOObjectID, selector: CMIOObjectPropertySelector) throws -> [CMIOObjectID] {
        var address = address(selector)
        var size: UInt32 = 0
        var status = CMIOObjectGetPropertyDataSize(object, &address, 0, nil, &size)
        guard status == noErr else { throw ControlError.call("listing objects", status) }
        var ids = [CMIOObjectID](repeating: 0, count: Int(size) / MemoryLayout<CMIOObjectID>.size)
        var used: UInt32 = 0
        status = CMIOObjectGetPropertyData(object, &address, 0, nil, size, &used, &ids)
        guard status == noErr else { throw ControlError.call("listing objects", status) }
        return Array(ids.prefix(Int(used) / MemoryLayout<CMIOObjectID>.size))
    }

    private static func string(of object: CMIOObjectID, selector: CMIOObjectPropertySelector) throws -> String {
        var address = address(selector)
        var value: Unmanaged<CFString>?
        var used: UInt32 = 0
        let status = withUnsafeMutablePointer(to: &value) {
            CMIOObjectGetPropertyData(object, &address, 0, nil, UInt32(MemoryLayout<CFString?>.size), &used, $0)
        }
        guard status == noErr, let value else { throw ControlError.call("reading a property", status) }
        return value.takeRetainedValue() as String
    }

    private static func address(_ selector: CMIOObjectPropertySelector) -> CMIOObjectPropertyAddress {
        CMIOObjectPropertyAddress(
            mSelector: selector,
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
    }
}
