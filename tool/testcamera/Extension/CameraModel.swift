// What the camera extension does with commands and capturing clients, apart
// from CoreMediaIO itself, which `CameraBackend` stands for, so that the checks
// in tool/testcamera/checks can drive it with failures of their own.

import CoreGraphics
import Foundation
import ImageIO

protocol CameraBackend: AnyObject {
    associatedtype Device: AnyObject
    /// A device with its stream, not yet known to the system.
    func makeDevice(width: Int, height: Int) throws -> Device
    func add(_ device: Device) throws
    func remove(_ device: Device) throws
    func startFrames(on device: Device)
    func stopFrames()
    func stateChanged()
}

/// Start and stop calls of one stream. Capture runs from the first start to the
/// last stop, and a stream whose device left the system counts nothing more. The
/// system starts a stream once however many apps capture from it, but nothing
/// promises that, so the calls are counted rather than taken as on and off.
struct StreamClients {
    private(set) var count = 0
    private(set) var ended = false

    /// Whether capture has to start.
    mutating func start() -> Bool {
        guard !ended else { return false }
        count += 1
        return count == 1
    }

    /// Whether capture has to stop.
    mutating func stop() -> Bool {
        guard !ended, count > 0 else { return false }
        count -= 1
        return count == 0
    }

    /// Whether capture has to stop.
    mutating func end() -> Bool {
        defer { ended = true; count = 0 }
        return !ended && count > 0
    }
}

enum CommandError: Error, CustomStringConvertible {
    case badSize(Int, Int)
    case badImage
    case removingDevice(String)
    case addingDevice(String)

    var description: String {
        switch self {
        case let .badSize(width, height): "unsupported frame size \(width)x\(height)"
        case .badImage: "the image could not be decoded"
        case let .removingDevice(reason): "removing the device failed: \(reason)"
        case let .addingDevice(reason): "adding the device failed: \(reason)"
        }
    }
}

/// Not thread-safe: the extension calls it only on its queue.
final class CameraModel<Backend: CameraBackend> {
    private(set) var state = TestCameraState(
        connected: false, width: TestCamera.defaultWidth, height: TestCamera.defaultHeight,
        animate: true, hasImage: false, appliedID: nil, framedID: nil, failedID: nil, error: nil,
        streaming: false, results: [])
    private(set) var image: CGImage?
    /// Bumped whenever what a frame shows changes.
    private(set) var pictureVersion = 0
    private(set) var device: Backend.Device?
    private var clients = StreamClients()
    private weak var backend: Backend?

    init(backend: Backend) {
        self.backend = backend
    }

    /// Brings up the camera as the extension starts.
    func start() {
        do {
            try addDevice(width: state.width, height: state.height)
            state.connected = true
        } catch {
            state.error = String(describing: error)
        }
        backend?.stateChanged()
    }

    /// Applies all of the command or, if that fails, keeps the configuration and
    /// reports why with `failedID`. When the device left the system but the new one
    /// could not be added, the state shows the camera disconnected, as it is.
    func apply(_ command: TestCameraCommand) throws {
        do {
            try applyOrThrow(command)
        } catch {
            state.failedID = command.id
            state.error = String(describing: error)
            record(TestCameraResult(id: command.id, error: state.error, connected: state.connected,
                                    width: state.width, height: state.height))
            backend?.stateChanged()
            throw error
        }
        backend?.stateChanged()
    }

    private func applyOrThrow(_ command: TestCameraCommand) throws {
        let width = command.width ?? state.width
        let height = command.height ?? state.height
        guard width >= 16, height >= 16, width <= 4096, height <= 4096 else {
            throw CommandError.badSize(width, height)
        }
        var newImage = image
        if let encoded = command.image {
            newImage = encoded.isEmpty ? nil : try Self.decode(encoded)
        }
        let connected = command.connected ?? state.connected
        let resized = width != state.width || height != state.height
        if device != nil && (resized || !connected) {
            try removeDevice()
            state.connected = false
            supersedeResults(by: command.id)
        }
        if connected && device == nil {
            try addDevice(width: width, height: height)
            state.connected = true
        }
        state.width = width
        state.height = height
        state.animate = command.animate ?? state.animate
        image = newImage
        state.hasImage = newImage != nil
        pictureVersion += 1
        state.appliedID = command.id
        supersedeResults(by: command.id)
        record(TestCameraResult(id: command.id, error: nil, connected: connected, width: width, height: height))
    }

    private func addDevice(width: Int, height: Int) throws {
        guard let backend else { return }
        do {
            let created = try backend.makeDevice(width: width, height: height)
            try backend.add(created)
            device = created
            clients = StreamClients()
        } catch {
            throw CommandError.addingDevice(String(describing: error))
        }
    }

    /// The device stays if the system kept it, so removing it can be tried again.
    private func removeDevice() throws {
        guard let backend, let current = device else { return }
        do {
            try backend.remove(current)
        } catch {
            throw CommandError.removingDevice(String(describing: error))
        }
        device = nil
        if clients.end() {
            backend.stopFrames()
        }
        state.streaming = false
    }

    func streamStarted(on source: Backend.Device) {
        guard source === device else { return }
        if clients.start() {
            backend?.startFrames(on: source)
        }
        state.streaming = clients.count > 0
        backend?.stateChanged()
    }

    func streamStopped(on source: Backend.Device) {
        guard source === device else { return }
        if clients.stop() {
            backend?.stopFrames()
        }
        state.streaming = clients.count > 0
        backend?.stateChanged()
    }

    /// Unmatched start calls of the current device's stream.
    var streamStarts: Int { clients.count }

    /// A frame drawn after the last applied command went out.
    func frameSent() {
        guard let appliedID = state.appliedID, state.framedID != appliedID else { return }
        state.framedID = appliedID
        if let index = state.results.lastIndex(where: { $0.id == appliedID }) {
            state.results[index].framed = true
        }
        backend?.stateChanged()
    }

    private func supersedeResults(by id: String) {
        for index in state.results.indices where state.results[index].error == nil && state.results[index].id != id {
            state.results[index].supersededBy = id
        }
    }

    private func record(_ result: TestCameraResult) {
        state.results.append(result)
        state.results.removeFirst(max(0, state.results.count - TestCameraState.keptResults))
    }

    private static func decode(_ encoded: String) throws -> CGImage {
        guard let data = Data(base64Encoded: encoded),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let decoded = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { throw CommandError.badImage }
        return decoded
    }
}
