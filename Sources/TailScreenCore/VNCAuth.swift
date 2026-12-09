import Foundation
import CommonCrypto
import CryptoKit
import Security

public enum VNCAuth {
    /// Standard RFB Security Type 2 (VNC Authentication): DES-ECB with bit-reversed 8-byte key.
    public static func vncAuthResponse(challenge: Data, password: String) -> Data {
        precondition(challenge.count == 16, "RFB VNC Auth challenge must be 16 bytes")
        var keyBytes = [UInt8](repeating: 0, count: 8)
        let pwBytes = Array(password.utf8)
        for i in 0..<min(8, pwBytes.count) {
            keyBytes[i] = reverseBits(pwBytes[i])
        }

        var output = [UInt8](repeating: 0, count: 16)
        var outLen = 0
        let status = challenge.withUnsafeBytes { challPtr in
            CCCrypt(
                CCOperation(kCCEncrypt),
                CCAlgorithm(kCCAlgorithmDES),
                CCOptions(kCCOptionECBMode),
                keyBytes,
                8,
                nil,
                challPtr.baseAddress,
                16,
                &output,
                16,
                &outLen
            )
        }
        guard status == kCCSuccess, outLen == 16 else {
            return Data(repeating: 0, count: 16)
        }
        return Data(output)
    }

    private static func reverseBits(_ b: UInt8) -> UInt8 {
        var x = b
        var res: UInt8 = 0
        for _ in 0..<8 {
            res = (res << 1) | (x & 1)
            x >>= 1
        }
        return res
    }

    /// RFB Security Type 30 (Apple Diffie-Hellman / ARD).
    public static func appleDHResponse(
        generator: UInt16,
        keyLength: Int,
        primeData: Data,
        serverPublicKeyData: Data,
        username: String,
        password: String
    ) -> (ciphertext: Data, clientPublicKey: Data) {
        var privBytes = [UInt8](repeating: 0, count: keyLength)
        _ = SecRandomCopyBytes(kSecRandomDefault, keyLength, &privBytes)
        privBytes[0] &= 0x7F // ensure positive < prime when prime is full-width
        if privBytes.allSatisfy({ $0 == 0 }) {
            privBytes[keyLength - 1] = 3
        }

        let g = BigUInt(UInt64(generator))
        let p = BigUInt(bigEndianData: primeData)
        let serverPub = BigUInt(bigEndianData: serverPublicKeyData)
        let priv = BigUInt(bigEndianData: Data(privBytes))

        let clientPub = BigUInt.modPow(g, priv, p)
        let sharedSecret = BigUInt.modPow(serverPub, priv, p)

        let sharedData = sharedSecret.bigEndianData(paddedTo: keyLength)
        let md5Digest = Data(Insecure.MD5.hash(data: sharedData))

        var plaintext = [UInt8](repeating: 0, count: 128)
        let userBytes = Array(username.utf8)
        for i in 0..<min(63, userBytes.count) {
            plaintext[i] = userBytes[i]
        }
        let passBytes = Array(password.utf8)
        for i in 0..<min(63, passBytes.count) {
            plaintext[64 + i] = passBytes[i]
        }

        var ciphertext = [UInt8](repeating: 0, count: 128)
        var outLen = 0
        let status = md5Digest.withUnsafeBytes { keyPtr in
            CCCrypt(
                CCOperation(kCCEncrypt),
                CCAlgorithm(kCCAlgorithmAES128),
                CCOptions(kCCOptionECBMode),
                keyPtr.baseAddress,
                16,
                nil,
                plaintext,
                128,
                &ciphertext,
                128,
                &outLen
            )
        }
        let cipherData = (status == kCCSuccess && outLen == 128) ? Data(ciphertext) : Data(repeating: 0, count: 128)
        return (cipherData, clientPub.bigEndianData(paddedTo: keyLength))
    }
}

/// Minimal arbitrary-precision unsigned integer (base 2^32 limbs, little-endian) for Apple DH modPow.
public struct BigUInt: Equatable, Sendable {
    // Limbs stored little-endian, each in 0..<2^32
    private var limbs: [UInt32]

    public init(_ value: UInt64) {
        if value == 0 {
            self.limbs = []
        } else if value <= UInt32.max {
            self.limbs = [UInt32(value)]
        } else {
            self.limbs = [UInt32(value & 0xFFFF_FFFF), UInt32(value >> 32)]
        }
    }

    public init(limbs: [UInt32]) {
        self.limbs = limbs
        normalize()
    }

    public init(bigEndianData data: Data) {
        let bytes = Array(data)
        var result: [UInt32] = []
        var i = bytes.count
        while i > 0 {
            let start = max(0, i - 4)
            var word: UInt32 = 0
            for j in start..<i {
                word = (word << 8) | UInt32(bytes[j])
            }
            result.append(word)
            i = start
        }
        self.limbs = result
        normalize()
    }

    public func bigEndianData(paddedTo length: Int) -> Data {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(max(length, limbs.count * 4))
        for limb in limbs {
            bytes.append(UInt8(limb & 0xFF))
            bytes.append(UInt8((limb >> 8) & 0xFF))
            bytes.append(UInt8((limb >> 16) & 0xFF))
            bytes.append(UInt8((limb >> 24) & 0xFF))
        }
        while bytes.last == 0 && bytes.count > 0 {
            bytes.removeLast()
        }
        bytes.reverse()
        if bytes.count < length {
            return Data(repeating: 0, count: length - bytes.count) + Data(bytes)
        } else if bytes.count > length {
            return Data(bytes.suffix(length))
        }
        return Data(bytes)
    }

    private mutating func normalize() {
        while limbs.last == 0 {
            limbs.removeLast()
        }
    }

    public var isZero: Bool { limbs.isEmpty }

    public var bitWidth: Int {
        guard let top = limbs.last else { return 0 }
        return (limbs.count - 1) * 32 + (32 - top.leadingZeroBitCount)
    }

    public func bit(at index: Int) -> Bool {
        let wordIndex = index / 32
        guard wordIndex < limbs.count else { return false }
        return (limbs[wordIndex] >> (index % 32)) & 1 == 1
    }

    public static func < (lhs: BigUInt, rhs: BigUInt) -> Bool {
        if lhs.limbs.count != rhs.limbs.count {
            return lhs.limbs.count < rhs.limbs.count
        }
        for i in stride(from: lhs.limbs.count - 1, through: 0, by: -1) {
            if lhs.limbs[i] != rhs.limbs[i] {
                return lhs.limbs[i] < rhs.limbs[i]
            }
        }
        return false
    }

    public static func >= (lhs: BigUInt, rhs: BigUInt) -> Bool {
        !(lhs < rhs)
    }

    private mutating func shiftLeftOneAndSetBit(_ bit: Bool) {
        var carry: UInt32 = bit ? 1 : 0
        for i in 0..<limbs.count {
            let nextCarry = limbs[i] >> 31
            limbs[i] = (limbs[i] << 1) | carry
            carry = nextCarry
        }
        if carry != 0 {
            limbs.append(carry)
        }
    }

    private mutating func subtractInPlace(_ other: BigUInt) {
        var borrow: Int64 = 0
        for i in 0..<limbs.count {
            let rhsVal: Int64 = i < other.limbs.count ? Int64(other.limbs[i]) : 0
            var diff = Int64(limbs[i]) - rhsVal - borrow
            if diff < 0 {
                diff += 1 << 32
                borrow = 1
            } else {
                borrow = 0
            }
            limbs[i] = UInt32(diff)
        }
        normalize()
    }

    public static func multiply(_ a: BigUInt, _ b: BigUInt) -> BigUInt {
        guard !a.isZero && !b.isZero else { return BigUInt(0) }
        var out = [UInt32](repeating: 0, count: a.limbs.count + b.limbs.count)
        for i in 0..<a.limbs.count {
            var carry: UInt64 = 0
            let ai = UInt64(a.limbs[i])
            for j in 0..<b.limbs.count {
                let prod = ai * UInt64(b.limbs[j]) + UInt64(out[i + j]) + carry
                out[i + j] = UInt32(prod & 0xFFFF_FFFF)
                carry = prod >> 32
            }
            if carry > 0 {
                out[i + b.limbs.count] &+= UInt32(carry)
            }
        }
        return BigUInt(limbs: out)
    }

    public static func mod(_ a: BigUInt, _ modulus: BigUInt) -> BigUInt {
        precondition(!modulus.isZero, "Division by zero")
        if a < modulus { return a }
        var remainder = BigUInt(0)
        for bitIdx in stride(from: a.bitWidth - 1, through: 0, by: -1) {
            remainder.shiftLeftOneAndSetBit(a.bit(at: bitIdx))
            if remainder >= modulus {
                remainder.subtractInPlace(modulus)
            }
        }
        return remainder
    }

    public static func modPow(_ base: BigUInt, _ exponent: BigUInt, _ modulus: BigUInt) -> BigUInt {
        precondition(!modulus.isZero, "Modulus cannot be zero")
        if modulus == BigUInt(1) { return BigUInt(0) }
        var result = BigUInt(1)
        var b = mod(base, modulus)
        let bits = exponent.bitWidth
        for i in 0..<bits {
            if exponent.bit(at: i) {
                result = mod(multiply(result, b), modulus)
            }
            if i + 1 < bits {
                b = mod(multiply(b, b), modulus)
            }
        }
        return result
    }
}
