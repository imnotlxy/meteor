// Draws the frames for one configuration: the image fitted on white (or a
// checkerboard without one), and with animation a block running along a strip
// at the bottom, so every frame differs while the image stays readable.

import CoreGraphics
import CoreMedia
import CoreVideo

final class FrameRenderer {
    let format: CMVideoFormatDescription
    private let width: Int
    private let height: Int
    private let animate: Bool
    private let pool: CVPixelBufferPool
    private let still: [UInt8]
    private let bytesPerRow: Int
    private var stillBuffer: CVPixelBuffer?

    init?(width: Int, height: Int, image: CGImage?, animate: Bool) {
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, codecType: kCVPixelFormatType_32BGRA,
            width: Int32(width), height: Int32(height), extensions: nil, formatDescriptionOut: &format)
        let attributes: NSDictionary = [
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as NSDictionary,
        ]
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes, &pool)
        guard let format, let pool else { return nil }
        self.format = format
        self.pool = pool
        self.width = width
        self.height = height
        self.animate = animate
        bytesPerRow = width * 4
        var pixels = [UInt8](repeating: 0xff, count: bytesPerRow * height)
        let drawn = pixels.withUnsafeMutableBytes { bytes in
            Self.drawStill(into: bytes.baseAddress!, width: width, height: height, bytesPerRow: width * 4,
                           image: image, pictureHeight: animate ? height - Self.stripHeight(height) : height)
        }
        guard drawn else { return nil }
        still = pixels
    }

    static func stripHeight(_ height: Int) -> Int { max(8, height / 16) }

    func frame(index: Int) -> CVPixelBuffer? {
        if !animate, let stillBuffer { return stillBuffer }
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer) == kCVReturnSuccess,
              let buffer
        else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let targetRowBytes = CVPixelBufferGetBytesPerRow(buffer)
        still.withUnsafeBytes { source in
            for row in 0..<height {
                memcpy(base + row * targetRowBytes, source.baseAddress! + row * bytesPerRow, bytesPerRow)
            }
        }
        if animate {
            drawStrip(into: base, bytesPerRow: targetRowBytes, index: index)
        } else {
            // A still picture never changes, so its one buffer is sent again and again.
            stillBuffer = buffer
        }
        return buffer
    }

    private func drawStrip(into base: UnsafeMutableRawPointer, bytesPerRow: Int, index: Int) {
        let strip = Self.stripHeight(height)
        let block = max(8, width / 8)
        let step = max(1, width / Int(90))
        let start = index * step % (width + block) - block
        for row in (height - strip)..<height {
            let pixels = (base + row * bytesPerRow).assumingMemoryBound(to: UInt32.self)
            for column in 0..<width {
                let inBlock = column >= start && column < start + block
                pixels[column] = inBlock ? 0xff20_2020 : 0xffc0_c0c0
            }
        }
    }

    private static func drawStill(
        into data: UnsafeMutableRawPointer, width: Int, height: Int, bytesPerRow: Int,
        image: CGImage?, pictureHeight: Int
    ) -> Bool {
        guard let context = CGContext(
            data: data, width: width, height: height, bitsPerComponent: 8, bytesPerRow: bytesPerRow,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return false }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        // Context coordinates start at the bottom, so the picture sits above the strip.
        let area = CGRect(x: 0, y: height - pictureHeight, width: width, height: pictureHeight)
        if let image {
            // A quiet zone around the picture, whatever margin the image itself has.
            let area = area.insetBy(dx: CGFloat(min(width, height) / 20), dy: CGFloat(min(width, height) / 20))
            let scale = min(area.width / CGFloat(image.width), area.height / CGFloat(image.height))
            let size = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(
                x: area.midX - size.width / 2, y: area.midY - size.height / 2,
                width: size.width, height: size.height).integral)
        } else {
            let cell = max(8, min(width, height) / 12)
            context.setFillColor(gray: 0.35, alpha: 1)
            for row in stride(from: 0, to: pictureHeight, by: cell) {
                for column in stride(from: 0, to: width, by: cell) where (row / cell + column / cell) % 2 == 0 {
                    context.fill(CGRect(x: column, y: Int(area.minY) + row, width: cell, height: cell)
                        .intersection(area))
                }
            }
        }
        return true
    }
}
