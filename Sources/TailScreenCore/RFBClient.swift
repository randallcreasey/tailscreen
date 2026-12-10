import Foundation
import AppKit
import Darwin

@MainActor
public protocol RFBClientDelegate: AnyObject {
    func rfbDidConnect(desktopName: String, width: Int, height: Int)
    func rfbDidUpdateFramebuffer(_ image: CGImage, width: Int, height: Int)
    func rfbDidReceiveServerClipboard(_ text: String)
    func rfbDidUpdateCursor(_ image: CGImage, hotX: Int, hotY: Int)
    func rfbDidDisconnect(error: Error?)
}

public struct RFBCredentials: Sendable {
    public let username: String
    public let password: String

    public init(username: String = "", password: String = "") {
        self.username = username
        self.password = password
    }
}

public final class RFBClient: @unchecked Sendable {
    public weak var delegate: RFBClientDelegate?

    private let host: String
    private let port: UInt16
    private let credentialProvider: @Sendable (Bool) -> RFBCredentials?

    private var socketFD: Int32 = -1

    // RA2/RA2_256 encrypted transport, set once the RSA random exchange completes.
    private var ra2ClientKey: Data?
    private var ra2ServerKey: Data?
    private var ra2SendIndex: UInt64 = 0
    private var ra2RecvIndex: UInt64 = 0
    private var ra2PlainBuffer = Data()
    private let ra2WriteLock = NSLock()
    private let sendQueue = DispatchQueue(label: "TailScreen.RFB.Send")
    private let stateLock = NSLock()
    private var isClosing = false

    private let zrleInflator = ZlibInflator()
    private let zlibInflator = ZlibInflator()
    private var framebuffer = Framebuffer(width: 1280, height: 800)

    public init(host: String, port: UInt16 = 5900, credentialProvider: @escaping @Sendable (Bool) -> RFBCredentials?) {
        self.host = host
        self.port = port
        self.credentialProvider = credentialProvider
    }

    deinit {
        disconnect()
    }

    public func connect() {
        Thread.detachNewThread { [weak self] in
            self?.runSession()
        }
    }

    public func disconnect() {
        stateLock.lock()
        isClosing = true
        let fd = socketFD
        socketFD = -1
        stateLock.unlock()

        if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
    }

    public func sendKeyEvent(keySym: UInt32, down: Bool) {
        var buf = Data(capacity: 8)
        buf.append(4) // KeyEvent
        buf.append(down ? 1 : 0)
        buf.append(0)
        buf.append(0)
        appendUInt32(keySym, to: &buf)
        sendData(buf)
    }

    public func sendPointerEvent(x: Int, y: Int, buttonMask: UInt8) {
        let cx = UInt16(clamping: max(0, x))
        let cy = UInt16(clamping: max(0, y))
        var buf = Data(capacity: 6)
        buf.append(5) // PointerEvent
        buf.append(buttonMask)
        appendUInt16(cx, to: &buf)
        appendUInt16(cy, to: &buf)
        sendData(buf)
    }

    public func sendClientClipboard(_ text: String) {
        // RFB ClientCutText is traditionally ISO-8859-1, though wayvnc/neatvnc accepts UTF-8 bytes directly.
        let textData = text.data(using: .utf8) ?? text.data(using: .isoLatin1, allowLossyConversion: true) ?? Data()
        var buf = Data(capacity: 8 + textData.count)
        buf.append(6) // ClientCutText
        buf.append(0)
        buf.append(0)
        buf.append(0)
        appendUInt32(UInt32(textData.count), to: &buf)
        buf.append(textData)
        sendData(buf)
    }

    public func requestFullRefresh() {
        sendFramebufferUpdateRequest(incremental: false, x: 0, y: 0, w: framebuffer.width, h: framebuffer.height)
    }

    private func sendFramebufferUpdateRequest(incremental: Bool, x: Int, y: Int, w: Int, h: Int) {
        var buf = Data(capacity: 10)
        buf.append(3)
        buf.append(incremental ? 1 : 0)
        appendUInt16(UInt16(clamping: x), to: &buf)
        appendUInt16(UInt16(clamping: y), to: &buf)
        appendUInt16(UInt16(clamping: w), to: &buf)
        appendUInt16(UInt16(clamping: h), to: &buf)
        sendData(buf)
    }

    private func runSession() {
        var disconnectError: Error?
        do {
            let fd = try openTCPSocket(host: host, port: port)
            stateLock.lock()
            if isClosing {
                stateLock.unlock()
                Darwin.close(fd)
                return
            }
            socketFD = fd
            stateLock.unlock()

            try performHandshake(fd: fd)
            let desktopName = try performServerInit(fd: fd)
            try sendPixelFormatAndEncodings(fd: fd)

            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.delegate?.rfbDidConnect(
                    desktopName: desktopName,
                    width: self.framebuffer.width,
                    height: self.framebuffer.height
                )
            }

            sendFramebufferUpdateRequest(incremental: false, x: 0, y: 0, w: framebuffer.width, h: framebuffer.height)
            try messageLoop(fd: fd)
        } catch {
            stateLock.lock()
            let closing = isClosing
            stateLock.unlock()
            if !closing {
                disconnectError = error
            }
        }

        disconnect()
        DispatchQueue.main.async { [weak self] in
            self?.delegate?.rfbDidDisconnect(error: disconnectError)
        }
    }

    private func openTCPSocket(host: String, port: UInt16) throws -> Int32 {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP

        var res: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, String(port), &hints, &res)
        guard status == 0, let first = res else {
            let msg = String(cString: gai_strerror(status))
            throw RFBError.connectionFailed(msg)
        }
        defer { freeaddrinfo(res) }

        var lastErrno: Int32 = 0
        var ptr: UnsafeMutablePointer<addrinfo>? = first
        while let info = ptr {
            let fd = Darwin.socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            if fd >= 0 {
                var one: Int32 = 1
                setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
                var tv = timeval(tv_sec: 10, tv_usec: 0)
                setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

                if Darwin.connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen) == 0 {
                    // Clear receive timeout for idle RFB read loop; rely on keepalive/socket close
                    var zeroTV = timeval(tv_sec: 0, tv_usec: 0)
                    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &zeroTV, socklen_t(MemoryLayout<timeval>.size))
                    var keepAlive: Int32 = 1
                    setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &keepAlive, socklen_t(MemoryLayout<Int32>.size))
                    return fd
                }
                lastErrno = errno
                Darwin.close(fd)
            } else {
                lastErrno = errno
            }
            ptr = info.pointee.ai_next
        }
        throw RFBError.connectionFailed(String(cString: strerror(lastErrno)))
    }

    private func performHandshake(fd: Int32) throws {
        let serverVerData = try readExact(fd: fd, count: 12)
        guard let serverVer = String(data: serverVerData, encoding: .ascii),
              serverVer.hasPrefix("RFB ") else {
            throw RFBError.handshakeFailed("Invalid RFB greeting")
        }
        // Negotiate RFB 3.8
        let clientVer = Data("RFB 003.008\n".utf8)
        try writeAll(fd: fd, data: clientVer)

        let countByte = try readExact(fd: fd, count: 1)[0]
        if countByte == 0 {
            let errLen = Int(try readUInt32(fd: fd))
            let errData = try readExact(fd: fd, count: min(errLen, 4096))
            let reason = String(data: errData, encoding: .utf8) ?? "Server rejected connection"
            throw RFBError.handshakeFailed(reason)
        }

        let types = Array(try readExact(fd: fd, count: Int(countByte)))

        // Prefer 1 (None), then 129/5 (RSA-AES, wayvnc), then 30 (Apple DH),
        // then 2 (VNC Auth). RSA-AES first: neatvnc's Apple-DH handler
        // intermittently crashes the server (mpz_powm_sec divide-by-zero
        // during DH parameter generation, ~1/3 of attempts on wayvnc
        // 0.10.2/neatvnc 1.0.3), which forced manual Reconnect clicks.
        // RSA-AES also encrypts the session; Apple DH is plaintext after auth.
        let chosen: UInt8
        if types.contains(1) {
            chosen = 1
        } else if types.contains(129) {
            chosen = 129
        } else if types.contains(5) {
            chosen = 5
        } else if types.contains(30) {
            chosen = 30
        } else if types.contains(2) {
            chosen = 2
        } else {
            throw RFBError.unsupportedSecurity(types)
        }

        try writeAll(fd: fd, data: Data([chosen]))

        switch chosen {
        case 1:
            break
        case 2:
            let challenge = try readExact(fd: fd, count: 16)
            guard let creds = credentialProvider(false) else {
                throw RFBError.authenticationFailed("Cancelled")
            }
            let resp = VNCAuth.vncAuthResponse(challenge: challenge, password: creds.password)
            try writeAll(fd: fd, data: resp)
        case 30:
            let generator = try readUInt16(fd: fd)
            let keyLength = Int(try readUInt16(fd: fd))
            guard keyLength > 0 && keyLength <= 1024 else {
                throw RFBError.handshakeFailed("Invalid DH key length \(keyLength)")
            }
            let prime = try readExact(fd: fd, count: keyLength)
            let serverPub = try readExact(fd: fd, count: keyLength)
            guard let creds = credentialProvider(true) else {
                throw RFBError.authenticationFailed("Cancelled")
            }
            let (ciphertext, clientPub) = VNCAuth.appleDHResponse(
                generator: generator,
                keyLength: keyLength,
                primeData: prime,
                serverPublicKeyData: serverPub,
                username: creds.username,
                password: creds.password
            )
            try writeAll(fd: fd, data: ciphertext + clientPub)
        case 129, 5:
            try performRA2Handshake(fd: fd, is256: chosen == 129)
        default:
            break
        }

        let secResult = try readUInt32(fd: fd)
        if secResult != 0 {
            // In RFB 3.8 server sends error reason string after non-zero SecurityResult
            let reasonLen = Int((try? readUInt32(fd: fd)) ?? 0)
            let reasonData = reasonLen > 0 ? ((try? readExact(fd: fd, count: min(reasonLen, 4096))) ?? Data()) : Data()
            let reason = String(data: reasonData, encoding: .utf8) ?? "Invalid credentials"
            throw RFBError.authenticationFailed(reason)
        }
    }


    /// RSA-AES (5) / RSA-AES-256 (129), as offered by wayvnc/neatvnc.
    /// On return the encrypted transport is active and the caller reads the
    /// (encrypted) SecurityResult through the normal read path.
    private func performRA2Handshake(fd: Int32, is256: Bool) throws {
        let serverKeyBits = Int(try readUInt32(fd: fd))
        guard serverKeyBits >= 1024, serverKeyBits <= 8192 else {
            throw RFBError.handshakeFailed("Invalid RSA key length \(serverKeyBits)")
        }
        let serverByteLen = (serverKeyBits + 7) / 8
        let serverModulus = try readExact(fd: fd, count: serverByteLen)
        let serverExponent = try readExact(fd: fd, count: serverByteLen)
        var serverPubWire = Data()
        appendUInt32(UInt32(serverKeyBits), to: &serverPubWire)
        serverPubWire += serverModulus + serverExponent

        guard let clientPrivateKey = RA2Auth.generateClientKeyPair(),
              let clientPublicKey = SecKeyCopyPublicKey(clientPrivateKey),
              let (clientModulus, clientExponent) = RA2Auth.modulusAndExponent(of: clientPublicKey, byteLength: 256) else {
            throw RFBError.handshakeFailed("Could not generate client RSA key")
        }
        var clientPubWire = Data()
        appendUInt32(2048, to: &clientPubWire)
        clientPubWire += clientModulus + clientExponent
        try writeAll(fd: fd, data: clientPubWire)

        let encServerRandomLen = Int(try readUInt16(fd: fd))
        let encServerRandom = try readExact(fd: fd, count: encServerRandomLen)
        let decrypted = RA2Auth.decryptRandom(encServerRandom, with: clientPrivateKey)
        guard let serverRandom = decrypted,
              serverRandom.count == (is256 ? 32 : 16) else {
            throw RFBError.handshakeFailed("Could not decrypt server random")
        }

        let randomLen = is256 ? 32 : 16
        var clientRandomBytes = [UInt8](repeating: 0, count: randomLen)
        _ = SecRandomCopyBytes(kSecRandomDefault, randomLen, &clientRandomBytes)
        let clientRandom = Data(clientRandomBytes)
        guard let serverPublicKey = RA2Auth.publicKey(modulus: serverModulus, exponent: serverExponent),
              let encClientRandom = RA2Auth.encryptRandom(clientRandom, with: serverPublicKey) else {
            throw RFBError.handshakeFailed("Could not encrypt client random")
        }
        var randomMsg = Data()
        appendUInt16(UInt16(encClientRandom.count), to: &randomMsg)
        randomMsg += encClientRandom
        try writeAll(fd: fd, data: randomMsg)

        let keys = RA2Auth.sessionKeys(serverRandom: serverRandom, clientRandom: clientRandom, is256: is256)
        ra2ClientKey = keys.client
        ra2ServerKey = keys.server
        ra2SendIndex = 0
        ra2RecvIndex = 0
        ra2PlainBuffer = Data()

        // Everything from here is AES-EAX framed.
        let hashLen = is256 ? 32 : 20
        let serverHash = try readExact(fd: fd, count: hashLen)
        guard serverHash == RA2Auth.publicKeyHash(first: serverPubWire, second: clientPubWire, is256: is256) else {
            throw RFBError.handshakeFailed("RA2 server hash mismatch")
        }
        try writeAll(fd: fd, data: RA2Auth.publicKeyHash(first: clientPubWire, second: serverPubWire, is256: is256))

        let subtype = try readExact(fd: fd, count: 1)[0]
        guard subtype == 1 || subtype == 2 else {
            throw RFBError.handshakeFailed("Invalid RA2 subtype \(subtype)")
        }
        guard let creds = credentialProvider(subtype == 1) else {
            throw RFBError.authenticationFailed("Cancelled")
        }
        let username = subtype == 1 ? Array(creds.username.utf8.prefix(255)) : []
        let password = Array(creds.password.utf8.prefix(255))
        var credentialMsg = Data([UInt8(username.count)])
        credentialMsg += Data(username)
        credentialMsg.append(UInt8(password.count))
        credentialMsg += Data(password)
        try writeAll(fd: fd, data: credentialMsg)
    }

    private func performServerInit(fd: Int32) throws -> String {
        // Shared flag = 1 so existing sessions aren't kicked
        try writeAll(fd: fd, data: Data([1]))
        let w = Int(try readUInt16(fd: fd))
        let h = Int(try readUInt16(fd: fd))
        _ = try readExact(fd: fd, count: 16) // server pixel format
        let nameLen = Int(try readUInt32(fd: fd))
        let nameData = nameLen > 0 ? try readExact(fd: fd, count: min(nameLen, 4096)) : Data()
        let name = String(data: nameData, encoding: .utf8) ?? host
        framebuffer.resize(width: w, height: h)
        return name
    }

    private func sendPixelFormatAndEncodings(fd: Int32) throws {
        // SetPixelFormat: 32bpp, depth 24, little-endian, true-color, BGRA (R=16, G=8, B=0)
        var pf = Data(capacity: 20)
        pf.append(0) // msg type 0
        pf.append(contentsOf: [0, 0, 0])
        pf.append(32) // bits-per-pixel
        pf.append(24) // depth
        pf.append(0)  // big-endian = 0
        pf.append(1)  // true-color = 1
        appendUInt16(255, to: &pf) // red-max
        appendUInt16(255, to: &pf) // green-max
        appendUInt16(255, to: &pf) // blue-max
        pf.append(16) // red-shift
        pf.append(8)  // green-shift
        pf.append(0)  // blue-shift
        pf.append(contentsOf: [0, 0, 0])
        try writeAll(fd: fd, data: pf)

        // SetEncodings: ZRLE (16), CopyRect (1), Zlib (6), Raw (0), DesktopSize (-223), Cursor (-239)
        let encodings: [Int32] = [16, 1, 6, 0, -223, -239]
        var enc = Data(capacity: 4 + encodings.count * 4)
        enc.append(2) // msg type 2
        enc.append(0)
        appendUInt16(UInt16(encodings.count), to: &enc)
        for e in encodings {
            appendUInt32(UInt32(bitPattern: e), to: &enc)
        }
        try writeAll(fd: fd, data: enc)
    }

    private func messageLoop(fd: Int32) throws {
        while true {
            let msgType = try readExact(fd: fd, count: 1)[0]
            switch msgType {
            case 0: // FramebufferUpdate
                _ = try readExact(fd: fd, count: 1) // padding
                let rectCount = Int(try readUInt16(fd: fd))
                var hadVisualUpdate = false
                for _ in 0..<rectCount {
                    let x = Int(try readUInt16(fd: fd))
                    let y = Int(try readUInt16(fd: fd))
                    let w = Int(try readUInt16(fd: fd))
                    let h = Int(try readUInt16(fd: fd))
                    let encoding = Int32(bitPattern: try readUInt32(fd: fd))

                    switch encoding {
                    case 0: // Raw
                        let raw = try readExact(fd: fd, count: w * h * 4)
                        framebuffer.blitBGRA(x: x, y: y, w: w, h: h, source: raw)
                        hadVisualUpdate = true
                    case 1: // CopyRect
                        let srcX = Int(try readUInt16(fd: fd))
                        let srcY = Int(try readUInt16(fd: fd))
                        framebuffer.copyRect(srcX: srcX, srcY: srcY, dstX: x, dstY: y, w: w, h: h)
                        hadVisualUpdate = true
                    case 6: // Zlib
                        let compLen = Int(try readUInt32(fd: fd))
                        let comp = try readExact(fd: fd, count: compLen)
                        let inflated = try zlibInflator.decompress(comp, expectedOutputSize: w * h * 4)
                        framebuffer.blitBGRA(x: x, y: y, w: w, h: h, source: inflated)
                        hadVisualUpdate = true
                    case 16: // ZRLE
                        let compLen = Int(try readUInt32(fd: fd))
                        let comp = try readExact(fd: fd, count: compLen)
                        let inflated = try zrleInflator.decompress(comp, expectedOutputSize: w * h * 3)
                        try framebuffer.decodeZRLE(x: x, y: y, w: w, h: h, inflated: inflated)
                        hadVisualUpdate = true
                    case -223: // DesktopSize pseudo-encoding
                        framebuffer.resize(width: w, height: h)
                        hadVisualUpdate = true
                    case -239: // RichCursor pseudo-encoding
                        let pixelBytes = w * h * 4
                        let maskBytes = ((w + 7) / 8) * h
                        let cursorPixels = pixelBytes > 0 ? try readExact(fd: fd, count: pixelBytes) : Data()
                        let cursorMask = maskBytes > 0 ? try readExact(fd: fd, count: maskBytes) : Data()
                        if let cursorImg = buildCursorCGImage(w: w, h: h, pixels: cursorPixels, mask: cursorMask) {
                            DispatchQueue.main.async { [weak self] in
                                self?.delegate?.rfbDidUpdateCursor(cursorImg, hotX: x, hotY: y)
                            }
                        }
                    default:
                        throw RFBError.decodingFailed("Unsupported encoding \(encoding)")
                    }
                }

                if hadVisualUpdate, let img = framebuffer.makeCGImage() {
                    let curW = framebuffer.width
                    let curH = framebuffer.height
                    DispatchQueue.main.async { [weak self] in
                        self?.delegate?.rfbDidUpdateFramebuffer(img, width: curW, height: curH)
                    }
                }
                sendFramebufferUpdateRequest(incremental: true, x: 0, y: 0, w: framebuffer.width, h: framebuffer.height)

            case 1: // SetColourMapEntries
                _ = try readExact(fd: fd, count: 3)
                let count = Int(try readUInt16(fd: fd))
                if count > 0 { _ = try readExact(fd: fd, count: count * 6) }

            case 2: // Bell
                NSSound.beep()

            case 3: // ServerCutText
                _ = try readExact(fd: fd, count: 3)
                let len = Int(try readUInt32(fd: fd))
                let textData = len > 0 ? try readExact(fd: fd, count: min(len, 8_388_608)) : Data()
                let text = String(data: textData, encoding: .utf8)
                    ?? String(data: textData, encoding: .isoLatin1)
                    ?? ""
                DispatchQueue.main.async { [weak self] in
                    self?.delegate?.rfbDidReceiveServerClipboard(text)
                }

            default:
                throw RFBError.decodingFailed("Unknown RFB server message \(msgType)")
            }
        }
    }

    private func buildCursorCGImage(w: Int, h: Int, pixels: Data, mask: Data) -> CGImage? {
        guard w > 0, h > 0, w <= 128, h <= 128 else { return nil }
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let maskRowBytes = (w + 7) / 8
        pixels.withUnsafeBytes { pxPtr in
            mask.withUnsafeBytes { mkPtr in
                let px = pxPtr.bindMemory(to: UInt8.self)
                let mk = mkPtr.bindMemory(to: UInt8.self)
                for row in 0..<h {
                    for col in 0..<w {
                        let pIdx = (row * w + col) * 4
                        let mByte = mk[row * maskRowBytes + (col / 8)]
                        let visible = ((mByte >> (7 - (col % 8))) & 1) == 1
                        rgba[pIdx] = px[pIdx + 2]     // R
                        rgba[pIdx + 1] = px[pIdx + 1] // G
                        rgba[pIdx + 2] = px[pIdx]     // B
                        rgba[pIdx + 3] = visible ? 255 : 0
                    }
                }
            }
        }
        let data = Data(rgba)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(
            width: w,
            height: h,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    private func sendData(_ data: Data) {
        sendQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let fd = self.socketFD
            let closing = self.isClosing
            self.stateLock.unlock()
            guard fd >= 0, !closing else { return }
            try? self.writeAll(fd: fd, data: data)
        }
    }

    private func readExact(fd: Int32, count: Int) throws -> Data {
        if count == 0 { return Data() }
        if ra2ServerKey != nil {
            while ra2PlainBuffer.count < count {
                ra2PlainBuffer += try readRA2Frame(fd: fd)
            }
            let out = Data(ra2PlainBuffer.prefix(count))
            ra2PlainBuffer.removeFirst(count)
            return out
        }
        return try readRawExact(fd: fd, count: count)
    }

    private func readRA2Frame(fd: Int32) throws -> Data {
        guard let key = ra2ServerKey else { throw RFBError.disconnected }
        let header = try readRawExact(fd: fd, count: 2)
        let length = (Int(header[0]) << 8) | Int(header[1])
        let ciphertext = try readRawExact(fd: fd, count: length)
        let tag = try readRawExact(fd: fd, count: 16)
        var nonce = Data(repeating: 0, count: 16)
        var index = ra2RecvIndex
        for i in 0..<8 { nonce[i] = UInt8(index & 0xFF); index >>= 8 }
        guard let plaintext = AESEAX.decrypt(key: key, nonce: nonce, header: header, ciphertext: ciphertext, tag: tag) else {
            throw RFBError.handshakeFailed("RA2 message authentication failed")
        }
        ra2RecvIndex += 1
        return plaintext
    }

    private func readRawExact(fd: Int32, count: Int) throws -> Data {
        if count == 0 { return Data() }
        var buf = [UInt8](repeating: 0, count: count)
        var offset = 0
        while offset < count {
            let n = buf.withUnsafeMutableBytes { ptr in
                Darwin.recv(fd, ptr.baseAddress!.advanced(by: offset), count - offset, 0)
            }
            if n > 0 {
                offset += n
            } else if n == 0 {
                throw RFBError.disconnected
            } else {
                if errno == EINTR { continue }
                throw RFBError.disconnected
            }
        }
        return Data(buf)
    }

    private func writeAll(fd: Int32, data: Data) throws {
        if let key = ra2ClientKey {
            ra2WriteLock.lock()
            defer { ra2WriteLock.unlock() }
            var offset = 0
            while offset < data.count {
                let chunk = Data(data[offset..<min(offset + 16384, data.count)])
                var header = Data()
                appendUInt16(UInt16(chunk.count), to: &header)
                var nonce = Data(repeating: 0, count: 16)
                var index = ra2SendIndex
                for i in 0..<8 { nonce[i] = UInt8(index & 0xFF); index >>= 8 }
                let (ciphertext, tag) = AESEAX.encrypt(key: key, nonce: nonce, header: header, plaintext: chunk)
                try writeRawAll(fd: fd, data: header + ciphertext + tag)
                ra2SendIndex += 1
                offset += chunk.count
            }
            return
        }
        try writeRawAll(fd: fd, data: data)
    }

    private func writeRawAll(fd: Int32, data: Data) throws {
        var offset = 0
        let total = data.count
        try data.withUnsafeBytes { ptr in
            guard let base = ptr.baseAddress else { return }
            while offset < total {
                let n = Darwin.send(fd, base.advanced(by: offset), total - offset, 0)
                if n > 0 {
                    offset += n
                } else {
                    if errno == EINTR { continue }
                    throw RFBError.disconnected
                }
            }
        }
    }

    private func readUInt16(fd: Int32) throws -> UInt16 {
        let d = try readExact(fd: fd, count: 2)
        return (UInt16(d[0]) << 8) | UInt16(d[1])
    }

    private func readUInt32(fd: Int32) throws -> UInt32 {
        let d = try readExact(fd: fd, count: 4)
        return (UInt32(d[0]) << 24) | (UInt32(d[1]) << 16) | (UInt32(d[2]) << 8) | UInt32(d[3])
    }

    private func appendUInt16(_ val: UInt16, to data: inout Data) {
        data.append(UInt8((val >> 8) & 0xFF))
        data.append(UInt8(val & 0xFF))
    }

    private func appendUInt32(_ val: UInt32, to data: inout Data) {
        data.append(UInt8((val >> 24) & 0xFF))
        data.append(UInt8((val >> 16) & 0xFF))
        data.append(UInt8((val >> 8) & 0xFF))
        data.append(UInt8(val & 0xFF))
    }
}
