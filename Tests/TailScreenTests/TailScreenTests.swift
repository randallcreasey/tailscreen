import XCTest
import Foundation
import AppKit
@testable import TailScreenCore

final class TailScreenTests: XCTestCase {
    func testBigUIntModPow() {
        let g = BigUInt(5)
        let e = BigUInt(117)
        let m = BigUInt(19)
        XCTAssertTrue(BigUInt.modPow(g, e, m) == BigUInt(1))

        let g2 = BigUInt(2)
        let e2 = BigUInt(10)
        let m2 = BigUInt(1000)
        XCTAssertTrue(BigUInt.modPow(g2, e2, m2) == BigUInt(24))
    }

    func testAppleDHResponseLengths() {
        let prime = Data([0x00, 0xFB])
        let serverPub = Data([0x00, 0x09])
        let (cipher, clientPub) = VNCAuth.appleDHResponse(
            generator: 5,
            keyLength: 2,
            primeData: prime,
            serverPublicKeyData: serverPub,
            username: "user",
            password: "secretpassword123"
        )
        XCTAssertTrue(cipher.count == 128)
        XCTAssertTrue(clientPub.count == 2)
    }

    func testVncAuthDESDeterminism() {
        let challenge = Data(0..<16)
        let a = VNCAuth.vncAuthResponse(challenge: challenge, password: "password123")
        let b = VNCAuth.vncAuthResponse(challenge: challenge, password: "password")
        XCTAssertTrue(a.count == 16)
        XCTAssertTrue(a == b)
    }

    func testKeyMapperHybridAndOmarchy() {
        let mapper = KeyMapper(mode: .hybrid)

        let cmdW = mapper.handleKeyEvent(
            keyCode: 13,
            characters: "w",
            charactersIgnoringModifiers: "w",
            modifierFlags: [.command],
            down: true
        )
        XCTAssertTrue(cmdW.contains(KeyAction(keySym: X11KeySym.superL, down: true)))
        XCTAssertTrue(cmdW.contains(KeyAction(keySym: UInt32(UnicodeScalar("w").value), down: true)))

        let cmdC = mapper.handleKeyEvent(
            keyCode: 8,
            characters: "c",
            charactersIgnoringModifiers: "c",
            modifierFlags: [.command],
            down: true
        )
        XCTAssertTrue(cmdC.contains(KeyAction(keySym: X11KeySym.superL, down: false)))
        XCTAssertTrue(cmdC.contains(KeyAction(keySym: X11KeySym.controlL, down: true)))
        XCTAssertTrue(cmdC.contains(KeyAction(keySym: UInt32(UnicodeScalar("c").value), down: true)))

        let released = mapper.releaseAll()
        XCTAssertTrue(!released.isEmpty)
        XCTAssertTrue(mapper.releaseAll().isEmpty)
    }

    func testCtrlShiftLetterSendsLowercaseKeysymWithShift() {
        // Ctrl+Shift+C must be ctrl+shift+'c', not ctrl+shift+'C': the
        // uppercase keysym makes wayvnc consume Shift, breaking foot copy.
        let mapper = KeyMapper(mode: .hybrid)
        let actions = mapper.handleKeyEvent(
            keyCode: 8,
            characters: "C",
            charactersIgnoringModifiers: "C",
            modifierFlags: [.control, .shift],
            down: true
        )
        XCTAssertTrue(actions.contains(KeyAction(keySym: X11KeySym.controlL, down: true)))
        XCTAssertTrue(actions.contains(KeyAction(keySym: X11KeySym.shiftL, down: true)))
        XCTAssertTrue(actions.contains(KeyAction(keySym: UInt32(UnicodeScalar("c").value), down: true)))
        XCTAssertFalse(actions.contains(KeyAction(keySym: UInt32(UnicodeScalar("C").value), down: true)))

        // Same for Hybrid Cmd+Shift+V -> ctrl+shift+'v'.
        let mapper2 = KeyMapper(mode: .hybrid)
        let paste = mapper2.handleKeyEvent(
            keyCode: 9,
            characters: "V",
            charactersIgnoringModifiers: "V",
            modifierFlags: [.command, .shift],
            down: true
        )
        XCTAssertTrue(paste.contains(KeyAction(keySym: X11KeySym.controlL, down: true)))
        XCTAssertTrue(paste.contains(KeyAction(keySym: X11KeySym.shiftL, down: true)))
        XCTAssertTrue(paste.contains(KeyAction(keySym: UInt32(UnicodeScalar("v").value), down: true)))
        XCTAssertFalse(paste.contains(KeyAction(keySym: UInt32(UnicodeScalar("V").value), down: true)))
    }

    func testCmdPasteSynthesizedUpReleasesKeyAndCtrl() {
        // performKeyEquivalent consumes Cmd+V keyDown and AppKit sends no
        // keyUp; the view synthesizes the up. That up must release 'v'
        // without bouncing Ctrl back to Super while Cmd is still held, and
        // flagsChanged on Cmd release must then release Ctrl. Nothing may
        // remain pressed (the stuck "vgvgvg" repeat).
        let mapper = KeyMapper(mode: .hybrid)
        _ = mapper.handleFlagsChanged(modifierFlags: [.command])
        let down = mapper.handleKeyEvent(
            keyCode: 9,
            characters: "v",
            charactersIgnoringModifiers: "v",
            modifierFlags: [.command],
            down: true
        )
        XCTAssertTrue(down.contains(KeyAction(keySym: X11KeySym.controlL, down: true)))
        XCTAssertTrue(down.contains(KeyAction(keySym: UInt32(UnicodeScalar("v").value), down: true)))

        let up = mapper.handleKeyEvent(
            keyCode: 9,
            characters: "v",
            charactersIgnoringModifiers: "v",
            modifierFlags: [.command],
            down: false
        )
        XCTAssertEqual(up, [KeyAction(keySym: UInt32(UnicodeScalar("v").value), down: false)])

        let cmdReleased = mapper.handleFlagsChanged(modifierFlags: [])
        XCTAssertEqual(cmdReleased, [KeyAction(keySym: X11KeySym.controlL, down: false)])
        XCTAssertTrue(mapper.releaseAll().isEmpty)
    }

    func testKeyRepeatDownsAreSuppressed() {
        // macOS auto-repeat keyDowns for a held key must not re-send the
        // remote down; one down, one up, nothing stuck.
        let mapper = KeyMapper(mode: .hybrid)
        let first = mapper.handleKeyEvent(
            keyCode: 5,
            characters: "g",
            charactersIgnoringModifiers: "g",
            modifierFlags: [],
            down: true
        )
        XCTAssertEqual(first, [KeyAction(keySym: UInt32(UnicodeScalar("g").value), down: true)])
        for _ in 0..<5 {
            let repeatDown = mapper.handleKeyEvent(
                keyCode: 5,
                characters: "g",
                charactersIgnoringModifiers: "g",
                modifierFlags: [],
                down: true
            )
            XCTAssertTrue(repeatDown.isEmpty)
        }
        let up = mapper.handleKeyEvent(
            keyCode: 5,
            characters: "g",
            charactersIgnoringModifiers: "g",
            modifierFlags: [],
            down: false
        )
        XCTAssertEqual(up, [KeyAction(keySym: UInt32(UnicodeScalar("g").value), down: false)])
        XCTAssertTrue(mapper.releaseAll().isEmpty)
    }

    func testzrleAndCopyRect()  throws{
        let fb = Framebuffer(width: 4, height: 4)
        let solidPayload = Data([1, 0x11, 0x22, 0x33])
        try fb.decodeZRLE(x: 0, y: 0, w: 2, h: 2, inflated: solidPayload)
        XCTAssertTrue(fb.pixels[0] == 0xFF332211)
        XCTAssertTrue(fb.pixels[1 * 4 + 1] == 0xFF332211)

        fb.copyRect(srcX: 0, srcY: 0, dstX: 2, dstY: 2, w: 2, h: 2)
        XCTAssertTrue(fb.pixels[2 * 4 + 2] == 0xFF332211)
        XCTAssertTrue(fb.pixels[3 * 4 + 3] == 0xFF332211)
    }

    func testtailscaleJSONParsing()  throws{
        let json = """
        {
          "Peer": {
            "node1": {
              "ID": "n1",
              "HostName": "linux-box",
              "DNSName": "linux-box.tail123.ts.net.",
              "OS": "linux",
              "Online": true,
              "TailscaleIPs": ["100.64.0.2"]
            },
            "node2": {
              "ID": "n2",
              "HostName": "air",
              "DNSName": "air.tail123.ts.net.",
              "OS": "macOS",
              "Online": false,
              "TailscaleIPs": ["100.64.0.3"]
            }
          }
        }
        """.data(using: .utf8)!
        let peers = try TailscaleService.parseStatusJSON(json)
        XCTAssertTrue(peers.count == 2)
        XCTAssertTrue(peers[0].hostName == "linux-box")
        XCTAssertTrue(peers[0].dnsName == "linux-box.tail123.ts.net")
        XCTAssertTrue(peers[0].online)
    }

    func testtailscaleJSONWithoutPeerThrows() {
        // Status output with no "Peer" key (e.g. the app-bundle binary
        // returning an unusable document) must surface as an error, not an
        // empty peer list.
        let json = """
        {
          "Version": "1.104.2",
          "BackendState": "Running",
          "Self": { "HostName": "air" }
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try TailscaleService.parseStatusJSON(json))
    }

    func testAESEAXRoundTripAndTamper() {
        let key = Data((0..<32).map { UInt8($0) })
        let nonce = Data(repeating: 0, count: 16)
        let header = Data([0, 5])
        let plaintext = Data("hello tailscreen".utf8)
        let (ciphertext, tag) = AESEAX.encrypt(key: key, nonce: nonce, header: header, plaintext: plaintext)
        XCTAssertTrue(ciphertext.count == plaintext.count)
        XCTAssertTrue(tag.count == 16)
        XCTAssertTrue(AESEAX.decrypt(key: key, nonce: nonce, header: header, ciphertext: ciphertext, tag: tag) == plaintext)
        var badTag = tag; badTag[0] ^= 1
        XCTAssertTrue(AESEAX.decrypt(key: key, nonce: nonce, header: header, ciphertext: ciphertext, tag: badTag) == nil)
        // Empty plaintext (zero-length RA2 frame payload edge)
        let (emptyCipher, emptyTag) = AESEAX.encrypt(key: key, nonce: nonce, header: Data([0, 0]), plaintext: Data())
        XCTAssertTrue(AESEAX.decrypt(key: key, nonce: nonce, header: Data([0, 0]), ciphertext: emptyCipher, tag: emptyTag) == Data())
    }

    func testRA2SessionKeys() {
        let serverRandom = Data(repeating: 0xAA, count: 32)
        let clientRandom = Data(repeating: 0xBB, count: 32)
        let keys256 = RA2Auth.sessionKeys(serverRandom: serverRandom, clientRandom: clientRandom, is256: true)
        XCTAssertTrue(keys256.client.count == 32 && keys256.server.count == 32)
        XCTAssertTrue(keys256.client != keys256.server)
        let keys128 = RA2Auth.sessionKeys(serverRandom: Data(serverRandom.prefix(16)),
                                          clientRandom: Data(clientRandom.prefix(16)), is256: false)
        XCTAssertTrue(keys128.client.count == 16 && keys128.server.count == 16)
    }

    func testRSAPublicKeyDERRoundTrip() {
        let modulus = Data([0xC1] + [UInt8](repeating: 0x11, count: 255))
        let exponent = Data([0x01, 0x00, 0x01])
        let der = RA2Auth.rsaPublicKeyDER(modulus: modulus, exponent: exponent)
        let parsed = RA2Auth.parseRSAPublicKeyDER(der)
        XCTAssertTrue(parsed?.modulus.drop(while: { $0 == 0 }) == modulus.drop(while: { $0 == 0 }))
        XCTAssertTrue(parsed?.exponent == exponent)
    }
}
