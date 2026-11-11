// The camera extension: one device named "Meteor Test Camera" whose picture,
// frame size, animation and presence follow the commands written to the
// provider's command property (see TestCameraProtocol.swift). What it does with
// them is in CameraModel.swift; this is the CoreMediaIO side.

import CoreMediaIO
import Foundation
import IOKit.audio
import os.log

private let frameRate: Int32 = 30
private let log = OSLog(subsystem: "cc.lxy.meteor.testcamera", category: "extension")
private let commandProperty = CMIOExtensionProperty(rawValue: TestCamera.propertyName(TestCamera.commandSelector))
private let stateProperty = CMIOExtensionProperty(rawValue: TestCamera.propertyName(TestCamera.stateSelector))

/// Every source callback, the frame timer and all state run on `queue`.
final class ProviderSource: NSObject, CMIOExtensionProviderSource, CameraBackend {
    private(set) var provider: CMIOExtensionProvider!
    private let queue: DispatchQueue
    private var model: CameraModel<ProviderSource>!
    private var timer: DispatchSourceTimer?
    private var frames: (version: Int, renderer: FrameRenderer?)?
    private var frameIndex = 0

    init(queue: DispatchQueue) {
        self.queue = queue
        super.init()
        provider = CMIOExtensionProvider(source: self, clientQueue: queue)
        model = CameraModel(backend: self)
        queue.sync { model.start() }
    }

    func connect(to client: CMIOExtensionClient) throws {}

    func disconnect(from client: CMIOExtensionClient) {}

    var availableProperties: Set<CMIOExtensionProperty> {
        [.providerManufacturer, .providerName, commandProperty, stateProperty]
    }

    func providerProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionProviderProperties {
        let result = CMIOExtensionProviderProperties(dictionary: [:])
        if properties.contains(.providerManufacturer) {
            result.manufacturer = TestCamera.manufacturer
        }
        if properties.contains(.providerName) {
            result.name = TestCamera.deviceName
        }
        if properties.contains(commandProperty) {
            let writable = CMIOExtensionPropertyAttributes<AnyObject>(minValue: nil, maxValue: nil, validValues: nil, readOnly: false)
            result.setPropertyState(CMIOExtensionPropertyState<AnyObject>(value: "" as NSString, attributes: writable), forProperty: commandProperty)
        }
        if properties.contains(stateProperty) {
            result.setPropertyState(CMIOExtensionPropertyState<AnyObject>(value: encodedState() as NSString), forProperty: stateProperty)
        }
        return result
    }

    func setProviderProperties(_ providerProperties: CMIOExtensionProviderProperties) throws {
        guard let text = providerProperties.propertiesDictionary[commandProperty]?.value as? String else { return }
        let command = try JSONDecoder().decode(TestCameraCommand.self, from: Data(text.utf8))
        do {
            try model.apply(command)
        } catch {
            os_log("rejected command: %{public}@", log: log, type: .error, String(describing: error))
            throw error
        }
    }

    func makeDevice(width: Int, height: Int) throws -> DeviceSource {
        try DeviceSource(width: width, height: height, owner: self)
    }

    func add(_ device: DeviceSource) throws {
        try provider.addDevice(device.device)
    }

    func remove(_ device: DeviceSource) throws {
        try provider.removeDevice(device.device)
    }

    func streamStarted(on device: DeviceSource) {
        model.streamStarted(on: device)
    }

    func streamStopped(on device: DeviceSource) {
        model.streamStopped(on: device)
    }

    func startFrames(on device: DeviceSource) {
        timer?.cancel()
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        timer.schedule(deadline: .now(), repeating: 1.0 / Double(frameRate), leeway: .milliseconds(1))
        timer.setEventHandler { [weak self, weak device] in
            guard let self, let device else { return }
            self.sendFrame(on: device.stream)
        }
        timer.resume()
        self.timer = timer
    }

    func stopFrames() {
        timer?.cancel()
        timer = nil
    }

    private func sendFrame(on stream: CMIOExtensionStream) {
        let state = model.state
        if frames?.version != model.pictureVersion {
            frames = (model.pictureVersion,
                      FrameRenderer(width: state.width, height: state.height, image: model.image, animate: state.animate))
        }
        guard let renderer = frames?.renderer, let buffer = renderer.frame(index: frameIndex) else {
            os_log("rendering a frame failed", log: log, type: .error)
            return
        }
        frameIndex += 1
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: frameRate), presentationTimeStamp: now, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        let status = CMSampleBufferCreateForImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: buffer, dataReady: true,
            makeDataReadyCallback: nil, refcon: nil, formatDescription: renderer.format,
            sampleTiming: &timing, sampleBufferOut: &sample)
        guard status == noErr, let sample else {
            os_log("creating a sample buffer failed: %d", log: log, type: .error, status)
            return
        }
        stream.send(sample, discontinuity: [], hostTimeInNanoseconds: UInt64(now.seconds * Double(NSEC_PER_SEC)))
        model.frameSent()
    }

    private func encodedState() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return (try? String(decoding: encoder.encode(model.state), as: UTF8.self)) ?? "{}"
    }

    func stateChanged() {
        provider.notifyPropertiesChanged([stateProperty: CMIOExtensionPropertyState<AnyObject>(value: encodedState() as NSString)])
    }
}

final class DeviceSource: NSObject, CMIOExtensionDeviceSource {
    private(set) var device: CMIOExtensionDevice!
    private var streamSource: StreamSource!

    init(width: Int, height: Int, owner: ProviderSource) throws {
        super.init()
        device = CMIOExtensionDevice(
            localizedName: TestCamera.deviceName,
            deviceID: TestCamera.deviceID(width: width, height: height),
            legacyDeviceID: nil, source: self)
        streamSource = StreamSource(width: width, height: height, device: self, owner: owner)
        try device.addStream(streamSource.stream)
    }

    var stream: CMIOExtensionStream { streamSource.stream }

    var availableProperties: Set<CMIOExtensionProperty> {
        [.deviceTransportType, .deviceModel]
    }

    func deviceProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionDeviceProperties {
        let result = CMIOExtensionDeviceProperties(dictionary: [:])
        if properties.contains(.deviceTransportType) {
            result.transportType = Int(kIOAudioDeviceTransportTypeVirtual)
        }
        if properties.contains(.deviceModel) {
            result.model = TestCamera.deviceName
        }
        return result
    }

    func setDeviceProperties(_ deviceProperties: CMIOExtensionDeviceProperties) throws {}
}

final class StreamSource: NSObject, CMIOExtensionStreamSource {
    private(set) var stream: CMIOExtensionStream!
    private let format: CMIOExtensionStreamFormat
    private weak var owner: ProviderSource?
    /// Start and stop calls count for this device only; once it left the system,
    /// the model ignores them.
    private weak var device: DeviceSource?

    init(width: Int, height: Int, device: DeviceSource, owner: ProviderSource) {
        var description: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, codecType: kCVPixelFormatType_32BGRA,
            width: Int32(width), height: Int32(height), extensions: nil, formatDescriptionOut: &description)
        let frameDuration = CMTime(value: 1, timescale: frameRate)
        format = CMIOExtensionStreamFormat(
            formatDescription: description!, maxFrameDuration: frameDuration,
            minFrameDuration: frameDuration, validFrameDurations: nil)
        self.owner = owner
        self.device = device
        super.init()
        stream = CMIOExtensionStream(
            localizedName: TestCamera.deviceName,
            streamID: TestCamera.streamID(width: width, height: height),
            direction: .source, clockType: .hostTime, source: self)
    }

    var formats: [CMIOExtensionStreamFormat] { [format] }

    var availableProperties: Set<CMIOExtensionProperty> {
        [.streamActiveFormatIndex, .streamFrameDuration]
    }

    func streamProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionStreamProperties {
        let result = CMIOExtensionStreamProperties(dictionary: [:])
        if properties.contains(.streamActiveFormatIndex) {
            result.activeFormatIndex = 0
        }
        if properties.contains(.streamFrameDuration) {
            result.frameDuration = CMTime(value: 1, timescale: frameRate)
        }
        return result
    }

    func setStreamProperties(_ streamProperties: CMIOExtensionStreamProperties) throws {}

    func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool { true }

    func startStream() throws {
        guard let device else { return }
        owner?.streamStarted(on: device)
    }

    func stopStream() throws {
        guard let device else { return }
        owner?.streamStopped(on: device)
    }
}
