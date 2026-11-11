// `capture`: a client that captures from the test camera for the acceptance
// run, and reports what it gets to a file another process can read. Started
// through `open`, so that the camera permission is the host app's own.

import AVFoundation
import CoreImage
import Foundation

struct CaptureReport: Codable {
    var pid: Int32
    var frames = 0
    var width = 0
    var height = 0
    /// The text of a QR code in the latest decoded frame.
    var text: String?
    /// Why capture ended: "stopped" on SIGTERM, "disconnected" when the camera left.
    var ended: String?
    var error: String?
}

final class CaptureClient: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    private let reportPath: String
    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "capture")
    private var report = CaptureReport(pid: getpid())
    private let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])
    private var signals: [DispatchSourceSignal] = []
    private var observers: [NSObjectProtocol] = []

    init(reportPath: String) {
        self.reportPath = reportPath
    }

    func run() -> Never {
        queue.sync { write() }
        AVCaptureDevice.requestAccess(for: .video) { granted in
            self.queue.async {
                guard granted else { self.finish(error: "camera access denied") }
                self.start()
            }
        }
        // CoreMediaIO reports devices leaving the system on the main run loop.
        CFRunLoopRun()
        exit(0)
    }

    private func start() {
        let prefix = String(TestCamera.deviceID(width: 0, height: 0).uuidString.dropLast(8))
        let discovery = AVCaptureDevice.DiscoverySession(deviceTypes: [.external], mediaType: .video, position: .unspecified)
        guard let device = discovery.devices.first(where: { $0.uniqueID.hasPrefix(prefix) }) else {
            finish(error: "the test camera is not connected")
        }
        do {
            let input = try AVCaptureDeviceInput(device: device)
            let output = AVCaptureVideoDataOutput()
            output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            output.setSampleBufferDelegate(self, queue: queue)
            session.beginConfiguration()
            guard session.canAddInput(input), session.canAddOutput(output) else {
                finish(error: "the session does not take the camera")
            }
            session.addInput(input)
            session.addOutput(output)
            session.commitConfiguration()
        } catch {
            finish(error: String(describing: error))
        }
        observers.append(NotificationCenter.default.addObserver(
            forName: AVCaptureDevice.wasDisconnectedNotification, object: device, queue: nil
        ) { [weak self] _ in
            self?.queue.async { self?.finish(ended: "disconnected") }
        })
        signal(SIGTERM, SIG_IGN)
        let terminate = DispatchSource.makeSignalSource(signal: SIGTERM, queue: queue)
        terminate.setEventHandler { [weak self] in self?.finish(ended: "stopped") }
        terminate.resume()
        signals.append(terminate)
        session.startRunning()
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard report.ended == nil, let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        report.width = CVPixelBufferGetWidth(buffer)
        report.height = CVPixelBufferGetHeight(buffer)
        if report.frames % 10 == 0 {
            let codes = detector?.features(in: CIImage(cvPixelBuffer: buffer)) ?? []
            report.text = codes.compactMap { ($0 as? CIQRCodeFeature)?.messageString }.first
        }
        report.frames += 1
        write()
    }

    private func finish(ended: String? = nil, error: String? = nil) -> Never {
        session.stopRunning()
        report.ended = ended ?? "failed"
        report.error = error
        write()
        exit(error == nil ? 0 : 1)
    }

    private func write() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        try? encoder.encode(report).write(to: URL(fileURLWithPath: reportPath), options: .atomic)
    }
}
