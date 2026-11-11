// What the control command and the camera extension exchange. Both are custom
// properties of the extension's provider, which clients see as the CoreMediaIO
// plug-in object, so they stay reachable while the camera is disconnected.

import Foundation

enum TestCamera {
    static let deviceName = "Meteor Test Camera"
    static let manufacturer = "Meteor"
    static let defaultWidth = 1280
    static let defaultHeight = 720

    /// Write-only: a JSON `Command`. The extension has applied it when the write returns.
    static let commandSelector: UInt32 = fourCharCode("mtcm")
    /// Read-only: a JSON `State`; the extension notifies listeners whenever it changes.
    static let stateSelector: UInt32 = fourCharCode("mtst")

    static func propertyName(_ selector: UInt32) -> String {
        "4cc_\(fourCharString(selector))_glob_0000"
    }

    /// The device ID follows the frame size, so a size change looks like a different
    /// camera being plugged in, and reconnecting at the same size brings back the same one.
    static func deviceID(width: Int, height: Int) -> UUID {
        let w = UInt16(clamping: width), h = UInt16(clamping: height)
        return UUID(uuid: (
            0x6d, 0x65, 0x74, 0x65, 0x6f, 0x72, 0x40, 0x00,
            0x80, 0x00, 0x00, 0x00,
            UInt8(w >> 8), UInt8(w & 0xff), UInt8(h >> 8), UInt8(h & 0xff)
        ))
    }

    static func streamID(width: Int, height: Int) -> UUID {
        var bytes = deviceID(width: width, height: height).uuid
        bytes.7 = 0x01
        return UUID(uuid: bytes)
    }

    static func fourCharCode(_ text: String) -> UInt32 {
        text.utf8.reduce(0) { $0 << 8 | UInt32($1) }
    }

    static func fourCharString(_ code: UInt32) -> String {
        String(bytes: [24, 16, 8, 0].map { UInt8((code >> $0) & 0xff) }, encoding: .ascii) ?? "????"
    }
}

/// Fields left out keep their current value.
struct TestCameraCommand: Codable {
    var id: String
    var connected: Bool?
    var width: Int?
    var height: Int?
    var animate: Bool?
    /// A PNG or any other format ImageIO reads, base64 encoded; an empty string goes back
    /// to the built-in pattern.
    var image: String?
}

struct TestCameraState: Codable, Equatable {
    var connected: Bool
    var width: Int
    var height: Int
    var animate: Bool
    var hasImage: Bool
    /// The `id` of the last command applied, and of the last one whose picture was in a
    /// frame sent to a client.
    var appliedID: String?
    var framedID: String?
    /// The `id` of the last command refused, and why.
    var failedID: String?
    var error: String?
    /// Frames go out. The system starts the stream once for all apps that capture.
    var streaming: Bool
    /// What became of the latest commands, oldest first, so that a command learns its
    /// outcome however many others came after it (up to `keptResults`).
    var results: [TestCameraResult]

    static let keptResults = 64

    var expectedDeviceUIDs: [String] {
        connected ? [TestCamera.deviceID(width: width, height: height).uuidString] : []
    }

    func result(for id: String) -> TestCameraResult? {
        results.last { $0.id == id }
    }
}

struct TestCameraResult: Codable, Equatable {
    var id: String
    /// Nil if the command was applied.
    var error: String?
    /// Where the command left the camera.
    var connected: Bool
    var width: Int
    var height: Int
    /// A frame with the picture this command asked for went out to a client.
    var framed = false
    /// The latest command applied after this one, which may have changed what it asked for.
    var supersededBy: String?

    var expectedDeviceUIDs: [String] {
        connected ? [TestCamera.deviceID(width: width, height: height).uuidString] : []
    }
}

/// How far a sent command got, as the command line sees it.
enum CommandProgress: Equatable {
    case waiting
    case done
    case rejected(String)
    /// A later command changed what this one waits for before it was reached.
    case superseded(by: String)
}

extension TestCameraResult {
    /// The device list has to show the camera as this command left it; once a later
    /// command left it differently, that will not happen any more.
    func deviceProgress(devices: [String], current: TestCameraState) -> CommandProgress {
        if let error { return .rejected(error) }
        if devices == expectedDeviceUIDs { return .done }
        if let supersededBy, current.expectedDeviceUIDs != expectedDeviceUIDs { return .superseded(by: supersededBy) }
        return .waiting
    }

    /// A frame has to carry this command's picture; once a later command was applied
    /// first, the next frame carries that one's.
    var frameProgress: CommandProgress {
        if let error { return .rejected(error) }
        if framed { return .done }
        if let supersededBy { return .superseded(by: supersededBy) }
        return .waiting
    }
}
