import Foundation
import CommonCrypto
import CryptoKit
import Security

/// RSA-AES (RA2, security type 5) and RSA-AES-256 (RA2_256, type 129) support,
/// as offered by wayvnc/neatvnc. After the RSA random exchange, the whole
/// session is framed as AES-EAX messages: U16 length (associated data),
/// ciphertext, 16-byte MAC. Nonce is a 16-byte little-endian message index
/// starting at 0 in each direction.
public enum RA2Auth {

    // MARK: - Session keys and hashes

    public static func sessionKeys(serverRandom: Data, clientRandom: Data, is256: Bool) -> (client: Data, server: Data) {
        if is256 {
            return (Data(SHA256.hash(data: serverRandom + clientRandom)),
                    Data(SHA256.hash(data: clientRandom + serverRandom)))
        }
        return (Data(Insecure.SHA1.hash(data: serverRandom + clientRandom).prefix(16)),
                Data(Insecure.SHA1.hash(data: clientRandom + serverRandom).prefix(16)))
    }

    public static func publicKeyHash(first: Data, second: Data, is256: Bool) -> Data {
        if is256 { return Data(SHA256.hash(data: first + second)) }
        return Data(Insecure.SHA1.hash(data: first + second))
    }

    // MARK: - RSA helpers

    public static func generateClientKeyPair() -> SecKey? {
        let attrs: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits as String: 2048,
        ]
        var error: Unmanaged<CFError>?
        return SecKeyCreateRandomKey(attrs as CFDictionary, &error)
    }

    /// Modulus and exponent of an RSA public key, each zero-padded to `byteLength`.
    public static func modulusAndExponent(of publicKey: SecKey, byteLength: Int) -> (modulus: Data, exponent: Data)? {
        var error: Unmanaged<CFError>?
        guard let der = SecKeyCopyExternalRepresentation(publicKey, &error) as Data?,
              let (modulus, exponent) = parseRSAPublicKeyDER(der) else { return nil }
        return (pad(modulus, to: byteLength), pad(exponent, to: byteLength))
    }

    public static func publicKey(modulus: Data, exponent: Data) -> SecKey? {
        let der = rsaPublicKeyDER(modulus: modulus, exponent: exponent)
        let attrs: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPublic,
        ]
        var error: Unmanaged<CFError>?
        return SecKeyCreateWithData(der as CFData, attrs as CFDictionary, &error)
    }

    public static func encryptRandom(_ random: Data, with publicKey: SecKey) -> Data? {
        var error: Unmanaged<CFError>?
        return SecKeyCreateEncryptedData(publicKey, .rsaEncryptionPKCS1, random as CFData, &error) as Data?
    }

    public static func decryptRandom(_ ciphertext: Data, with privateKey: SecKey) -> Data? {
        var error: Unmanaged<CFError>?
        return SecKeyCreateDecryptedData(privateKey, .rsaEncryptionPKCS1, ciphertext as CFData, &error) as Data?
    }

    static func pad(_ data: Data, to length: Int) -> Data {
        let trimmed = Data(data.drop(while: { $0 == 0 }))
        if trimmed.count >= length { return Data(trimmed.suffix(length)) }
        return Data(repeating: 0, count: length - trimmed.count) + trimmed
    }

    // Minimal DER for RSAPublicKey ::= SEQUENCE { modulus INTEGER, exponent INTEGER }
    static func rsaPublicKeyDER(modulus: Data, exponent: Data) -> Data {
        func integer(_ value: Data) -> Data {
            var v = Data(value.drop(while: { $0 == 0 }))
            if v.isEmpty { v = Data([0]) }
            if v[0] & 0x80 != 0 { v = Data([0]) + v }
            return Data([0x02]) + derLength(v.count) + v
        }
        let body = integer(modulus) + integer(exponent)
        return Data([0x30]) + derLength(body.count) + body
    }

    static func derLength(_ length: Int) -> Data {
        if length < 0x80 { return Data([UInt8(length)]) }
        var bytes: [UInt8] = []
        var n = length
        while n > 0 { bytes.insert(UInt8(n & 0xFF), at: 0); n >>= 8 }
        return Data([0x80 | UInt8(bytes.count)] + bytes)
    }

    static func parseRSAPublicKeyDER(_ der: Data) -> (modulus: Data, exponent: Data)? {
        let bytes = [UInt8](der)
        var i = 0
        func readLength() -> Int? {
            guard i < bytes.count else { return nil }
            let first = bytes[i]; i += 1
            if first < 0x80 { return Int(first) }
            let count = Int(first & 0x7F)
            guard count > 0, count <= 4, i + count <= bytes.count else { return nil }
            var value = 0
            for _ in 0..<count { value = (value << 8) | Int(bytes[i]); i += 1 }
            return value
        }
        func readInteger() -> Data? {
            guard i < bytes.count, bytes[i] == 0x02 else { return nil }
            i += 1
            guard let len = readLength(), i + len <= bytes.count else { return nil }
            let value = Data(bytes[i..<(i + len)])
            i += len
            return value
        }
        guard bytes.count > 2, bytes[0] == 0x30 else { return nil }
        i = 1
        guard readLength() != nil,
              let modulus = readInteger(),
              let exponent = readInteger() else { return nil }
        return (modulus, exponent)
    }
}

/// AES-EAX (AES-128 or AES-256 depending on key length) over CommonCrypto AES.
public enum AESEAX {
    public static func encrypt(key: Data, nonce: Data, header: Data, plaintext: Data) -> (ciphertext: Data, tag: Data) {
        let n = omac(key: key, tweak: 0, message: nonce)
        let h = omac(key: key, tweak: 1, message: header)
        let ciphertext = ctrCrypt(key: key, initialCounter: n, data: plaintext)
        let c = omac(key: key, tweak: 2, message: ciphertext)
        return (ciphertext, xor(xor(n, h), c))
    }

    public static func decrypt(key: Data, nonce: Data, header: Data, ciphertext: Data, tag: Data) -> Data? {
        let n = omac(key: key, tweak: 0, message: nonce)
        let h = omac(key: key, tweak: 1, message: header)
        let c = omac(key: key, tweak: 2, message: ciphertext)
        guard xor(xor(n, h), c) == tag else { return nil }
        return ctrCrypt(key: key, initialCounter: n, data: ciphertext)
    }

    static func omac(key: Data, tweak: UInt8, message: Data) -> Data {
        var prefix = Data(repeating: 0, count: 16)
        prefix[15] = tweak
        return cmac(key: key, message: prefix + message)
    }

    static func cmac(key: Data, message: Data) -> Data {
        let l = aesEncryptBlock(key: key, block: Data(repeating: 0, count: 16))
        let k1 = gfDouble(l)
        let k2 = gfDouble(k1)
        let blockCount = max(1, (message.count + 15) / 16)
        var x = Data(repeating: 0, count: 16)
        for blockIndex in 0..<blockCount {
            let start = blockIndex * 16
            let end = min(start + 16, message.count)
            var block = Data(message[start..<end])
            if blockIndex == blockCount - 1 {
                if block.count == 16 {
                    block = xor(block, k1)
                } else {
                    block.append(0x80)
                    block += Data(repeating: 0, count: 16 - block.count)
                    block = xor(block, k2)
                }
            }
            x = aesEncryptBlock(key: key, block: xor(x, block))
        }
        return x
    }

    static func gfDouble(_ block: Data) -> Data {
        var out = [UInt8](repeating: 0, count: 16)
        var carry: UInt8 = 0
        for i in stride(from: 15, through: 0, by: -1) {
            out[i] = (block[i] << 1) | carry
            carry = block[i] >> 7
        }
        if carry != 0 { out[15] ^= 0x87 }
        return Data(out)
    }

    static func ctrCrypt(key: Data, initialCounter: Data, data: Data) -> Data {
        var out = Data(capacity: data.count)
        var counter = [UInt8](initialCounter)
        var offset = 0
        while offset < data.count {
            let keystream = aesEncryptBlock(key: key, block: Data(counter))
            let chunk = min(16, data.count - offset)
            for i in 0..<chunk {
                out.append(data[offset + i] ^ keystream[i])
            }
            offset += chunk
            // Increment counter as a 128-bit big-endian integer.
            var i = 15
            while i >= 0 {
                counter[i] &+= 1
                if counter[i] != 0 { break }
                i -= 1
            }
        }
        return out
    }

    static func aesEncryptBlock(key: Data, block: Data) -> Data {
        precondition(block.count == 16)
        var out = [UInt8](repeating: 0, count: 16)
        var outLen = 0
        let status = key.withUnsafeBytes { keyPtr in
            block.withUnsafeBytes { blockPtr in
                CCCrypt(
                    CCOperation(kCCEncrypt),
                    CCAlgorithm(kCCAlgorithmAES128),
                    CCOptions(kCCOptionECBMode),
                    keyPtr.baseAddress, key.count,
                    nil,
                    blockPtr.baseAddress, 16,
                    &out, 16, &outLen
                )
            }
        }
        precondition(status == kCCSuccess && outLen == 16, "AES block encrypt failed")
        return Data(out)
    }

    static func xor(_ a: Data, _ b: Data) -> Data {
        Data(zip(a, b).map { $0 ^ $1 })
    }
}
