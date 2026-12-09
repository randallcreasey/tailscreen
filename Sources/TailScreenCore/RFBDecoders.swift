import Foundation
import CoreGraphics
import zlib

public final class ZlibInflator {
    private var stream = z_stream()
    private var initialized = false

    public init() {
        let rc = inflateInit_(&stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        initialized = (rc == Z_OK)
    }

    deinit {
        if initialized {
            inflateEnd(&stream)
        }
    }

    public func decompress(_ compressed: Data, expectedOutputSize: Int? = nil) throws -> Data {
        guard initialized else {
            throw RFBError.decodingFailed("zlib stream not initialized")
        }
        if compressed.isEmpty { return Data() }

        var output = Data()
        output.reserveCapacity(expectedOutputSize ?? (compressed.count * 4))
        let chunkSize = max(4096, expectedOutputSize ?? 16384)
        var outBuf = [UInt8](repeating: 0, count: chunkSize)

        try compressed.withUnsafeBytes { inPtr in
            guard let base = inPtr.bindMemory(to: Bytef.self).baseAddress else { return }
            stream.next_in = UnsafeMutablePointer<Bytef>(mutating: base)
            stream.avail_in = uInt(compressed.count)

            while true {
                let status: Int32 = outBuf.withUnsafeMutableBufferPointer { outPtr in
                    stream.next_out = outPtr.baseAddress
                    stream.avail_out = uInt(chunkSize)
                    return inflate(&stream, Z_SYNC_FLUSH)
                }

                let produced = chunkSize - Int(stream.avail_out)
                if produced > 0 {
                    output.append(contentsOf: outBuf[0..<produced])
                }

                if status == Z_STREAM_END || (stream.avail_in == 0 && stream.avail_out > 0) {
                    break
                }
                if status == Z_BUF_ERROR && stream.avail_in == 0 {
                    break
                }
                if status != Z_OK && status != Z_BUF_ERROR {
                    throw RFBError.decodingFailed("zlib inflate failed with code \(status)")
                }
            }
        }
        return output
    }
}

public enum RFBError: LocalizedError {
    case connectionFailed(String)
    case handshakeFailed(String)
    case authenticationFailed(String)
    case unsupportedSecurity([UInt8])
    case decodingFailed(String)
    case disconnected

    public var errorDescription: String? {
        switch self {
        case .connectionFailed(let m): return "Connection failed: \(m)"
        case .handshakeFailed(let m): return "RFB handshake failed: \(m)"
        case .authenticationFailed(let m): return "Authentication failed: \(m)"
        case .unsupportedSecurity(let types): return "Unsupported VNC security types: \(types)"
        case .decodingFailed(let m): return "Decoding failed: \(m)"
        case .disconnected: return "Disconnected from server."
        }
    }
}

public final class Framebuffer {
    public private(set) var width: Int
    public private(set) var height: Int
    /// Stored as little-endian BGRA (`[B, G, R, 0xFF]`, i.e. `0xFF_RR_GG_BB` in UInt32).
    public private(set) var pixels: [UInt32]

    public init(width: Int, height: Int) {
        self.width = max(1, width)
        self.height = max(1, height)
        self.pixels = [UInt32](repeating: 0xFF18181B, count: self.width * self.height)
    }

    public func resize(width: Int, height: Int) {
        let w = max(1, width)
        let h = max(1, height)
        if w == self.width && h == self.height { return }
        self.width = w
        self.height = h
        self.pixels = [UInt32](repeating: 0xFF18181B, count: w * h)
    }

    public func fillRect(x: Int, y: Int, w: Int, h: Int, pixel: UInt32) {
        let x0 = max(0, x)
        let y0 = max(0, y)
        let x1 = min(width, x + w)
        let y1 = min(height, y + h)
        guard x0 < x1 && y0 < y1 else { return }
        pixels.withUnsafeMutableBufferPointer { buf in
            for row in y0..<y1 {
                let rowStart = row * width + x0
                for col in 0..<(x1 - x0) {
                    buf[rowStart + col] = pixel
                }
            }
        }
    }

    public func blitBGRA(x: Int, y: Int, w: Int, h: Int, source: Data) {
        guard w > 0, h > 0, x >= 0, y >= 0, x + w <= width, y + h <= height else { return }
        guard source.count >= w * h * 4 else { return }
        source.withUnsafeBytes { srcPtr in
            let src = srcPtr.bindMemory(to: UInt8.self)
            pixels.withUnsafeMutableBufferPointer { dst in
                for row in 0..<h {
                    let dstOffset = (y + row) * width + x
                    let srcOffset = row * w * 4
                    for col in 0..<w {
                        let i = srcOffset + col * 4
                        let b = UInt32(src[i])
                        let g = UInt32(src[i + 1])
                        let r = UInt32(src[i + 2])
                        dst[dstOffset + col] = 0xFF00_0000 | (r << 16) | (g << 8) | b
                    }
                }
            }
        }
    }

    public func copyRect(srcX: Int, srcY: Int, dstX: Int, dstY: Int, w: Int, h: Int) {
        guard w > 0, h > 0,
              srcX >= 0, srcY >= 0, srcX + w <= width, srcY + h <= height,
              dstX >= 0, dstY >= 0, dstX + w <= width, dstY + h <= height else { return }
        pixels.withUnsafeMutableBufferPointer { buf in
            if dstY > srcY {
                for row in stride(from: h - 1, through: 0, by: -1) {
                    copyRow(buf: buf, srcRow: srcY + row, dstRow: dstY + row, srcX: srcX, dstX: dstX, w: w)
                }
            } else {
                for row in 0..<h {
                    copyRow(buf: buf, srcRow: srcY + row, dstRow: dstY + row, srcX: srcX, dstX: dstX, w: w)
                }
            }
        }
    }

    private func copyRow(buf: UnsafeMutableBufferPointer<UInt32>, srcRow: Int, dstRow: Int, srcX: Int, dstX: Int, w: Int) {
        let sBase = srcRow * width + srcX
        let dBase = dstRow * width + dstX
        if dstX > srcX {
            for col in stride(from: w - 1, through: 0, by: -1) {
                buf[dBase + col] = buf[sBase + col]
            }
        } else {
            for col in 0..<w {
                buf[dBase + col] = buf[sBase + col]
            }
        }
    }

    public func decodeZRLE(x: Int, y: Int, w: Int, h: Int, inflated: Data) throws {
        guard x >= 0, y >= 0, x + w <= width, y + h <= height else { return }
        try inflated.withUnsafeBytes { rawPtr in
            let bytes = rawPtr.bindMemory(to: UInt8.self)
            var pos = 0
            let totalBytes = bytes.count

            @inline(__always)
            func readByte() throws -> UInt8 {
                guard pos < totalBytes else { throw RFBError.decodingFailed("ZRLE truncated byte") }
                let b = bytes[pos]
                pos += 1
                return b
            }

            @inline(__always)
            func readCPixel() throws -> UInt32 {
                guard pos + 3 <= totalBytes else { throw RFBError.decodingFailed("ZRLE truncated CPIXEL") }
                let b = UInt32(bytes[pos])
                let g = UInt32(bytes[pos + 1])
                let r = UInt32(bytes[pos + 2])
                pos += 3
                return 0xFF00_0000 | (r << 16) | (g << 8) | b
            }

            @inline(__always)
            func readRunLength() throws -> Int {
                var len = 1
                while true {
                    let b = try readByte()
                    len += Int(b)
                    if b != 255 { break }
                }
                return len
            }

            var tileBuf = [UInt32](repeating: 0, count: 64 * 64)
            var palette = [UInt32](repeating: 0, count: 128)

            var ty = 0
            while ty < h {
                let th = min(64, h - ty)
                var tx = 0
                while tx < w {
                    let tw = min(64, w - tx)
                    let tilePixels = tw * th
                    let subencoding = Int(try readByte())

                    if subencoding == 0 {
                        for i in 0..<tilePixels {
                            tileBuf[i] = try readCPixel()
                        }
                    } else if subencoding == 1 {
                        let color = try readCPixel()
                        for i in 0..<tilePixels {
                            tileBuf[i] = color
                        }
                    } else if subencoding >= 2 && subencoding <= 16 {
                        let paletteSize = subencoding
                        for p in 0..<paletteSize {
                            palette[p] = try readCPixel()
                        }
                        let bpp: Int
                        if paletteSize == 2 { bpp = 1 }
                        else if paletteSize <= 4 { bpp = 2 }
                        else { bpp = 4 }
                        let mask = (1 << bpp) - 1

                        for row in 0..<th {
                            var bitsInByte = 0
                            var currentByte: UInt8 = 0
                            for col in 0..<tw {
                                if bitsInByte == 0 {
                                    currentByte = try readByte()
                                    bitsInByte = 8
                                }
                                bitsInByte -= bpp
                                let idx = (Int(currentByte) >> bitsInByte) & mask
                                tileBuf[row * tw + col] = palette[min(idx, paletteSize - 1)]
                            }
                        }
                    } else if subencoding == 128 {
                        var idx = 0
                        while idx < tilePixels {
                            let color = try readCPixel()
                            let run = min(try readRunLength(), tilePixels - idx)
                            for _ in 0..<run {
                                tileBuf[idx] = color
                                idx += 1
                            }
                        }
                    } else if subencoding >= 130 && subencoding <= 255 {
                        let paletteSize = subencoding - 128
                        for p in 0..<paletteSize {
                            palette[p] = try readCPixel()
                        }
                        var idx = 0
                        while idx < tilePixels {
                            let b = try readByte()
                            let palIdx = min(Int(b & 0x7F), paletteSize - 1)
                            let color = palette[palIdx]
                            let run: Int
                            if (b & 0x80) == 0 {
                                run = 1
                            } else {
                                run = min(try readRunLength(), tilePixels - idx)
                            }
                            for _ in 0..<run {
                                tileBuf[idx] = color
                                idx += 1
                            }
                        }
                    } else {
                        throw RFBError.decodingFailed("Invalid ZRLE subencoding \(subencoding)")
                    }

                    pixels.withUnsafeMutableBufferPointer { dst in
                        for row in 0..<th {
                            let dstOffset = (y + ty + row) * width + (x + tx)
                            let srcOffset = row * tw
                            for col in 0..<tw {
                                dst[dstOffset + col] = tileBuf[srcOffset + col]
                            }
                        }
                    }

                    tx += 64
                }
                ty += 64
            }
        }
    }

    public func makeCGImage() -> CGImage? {
        let data = pixels.withUnsafeBytes { Data($0) }
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue)
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }
}
