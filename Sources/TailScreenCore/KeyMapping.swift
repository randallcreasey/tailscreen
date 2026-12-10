import Foundation
import AppKit

public enum X11KeySym {
    public static let backSpace: UInt32 = 0xFF08
    public static let tab: UInt32 = 0xFF09
    public static let `return`: UInt32 = 0xFF0D
    public static let escape: UInt32 = 0xFF1B
    public static let delete: UInt32 = 0xFFFF
    public static let home: UInt32 = 0xFF50
    public static let left: UInt32 = 0xFF51
    public static let up: UInt32 = 0xFF52
    public static let right: UInt32 = 0xFF53
    public static let down: UInt32 = 0xFF54
    public static let pageUp: UInt32 = 0xFF55
    public static let pageDown: UInt32 = 0xFF56
    public static let end: UInt32 = 0xFF57

    public static let f1: UInt32 = 0xFFBE
    public static let f2: UInt32 = 0xFFBF
    public static let f3: UInt32 = 0xFFC0
    public static let f4: UInt32 = 0xFFC1
    public static let f5: UInt32 = 0xFFC2
    public static let f6: UInt32 = 0xFFC3
    public static let f7: UInt32 = 0xFFC4
    public static let f8: UInt32 = 0xFFC5
    public static let f9: UInt32 = 0xFFC6
    public static let f10: UInt32 = 0xFFC7
    public static let f11: UInt32 = 0xFFC8
    public static let f12: UInt32 = 0xFFC9

    public static let shiftL: UInt32 = 0xFFE1
    public static let shiftR: UInt32 = 0xFFE2
    public static let controlL: UInt32 = 0xFFE3
    public static let controlR: UInt32 = 0xFFE4
    public static let capsLock: UInt32 = 0xFFE5
    public static let metaL: UInt32 = 0xFFE7
    public static let altL: UInt32 = 0xFFE9
    public static let altR: UInt32 = 0xFFEA
    public static let superL: UInt32 = 0xFFEB
    public static let superR: UInt32 = 0xFFEC
}

public struct KeyAction: Equatable, Sendable {
    public let keySym: UInt32
    public let down: Bool

    public init(keySym: UInt32, down: Bool) {
        self.keySym = keySym
        self.down = down
    }
}

public final class KeyMapper {
    public var mode: KeyMode
    private var activeModifiers: Set<UInt32> = []
    private var pressedKeySymsByKeyCode: [UInt16: UInt32] = [:]

    /// Keys that Hybrid mode maps from Cmd+<key> to Ctrl+<key> (editing & browser tabs).
    private static let hybridCtrlChars: Set<String> = ["c", "v", "x", "a", "z", "y", "f", "t", "l", "r", "s"]

    public init(mode: KeyMode = .hybrid) {
        self.mode = mode
    }

    public func releaseAll() -> [KeyAction] {
        var actions: [KeyAction] = []
        for (_, sym) in pressedKeySymsByKeyCode {
            actions.append(KeyAction(keySym: sym, down: false))
        }
        pressedKeySymsByKeyCode.removeAll()
        for mod in activeModifiers.sorted() {
            actions.append(KeyAction(keySym: mod, down: false))
        }
        activeModifiers.removeAll()
        return actions
    }

    public func handleFlagsChanged(modifierFlags: NSEvent.ModifierFlags) -> [KeyAction] {
        let desired = desiredModifiers(from: modifierFlags, forceCommandAsCtrl: false)
        return transitionModifiers(to: desired)
    }

    public func handleKeyEvent(
        keyCode: UInt16,
        characters: String?,
        charactersIgnoringModifiers: String?,
        modifierFlags: NSEvent.ModifierFlags,
        down: Bool
    ) -> [KeyAction] {
        if !down {
            var actions: [KeyAction] = []
            if let sym = pressedKeySymsByKeyCode.removeValue(forKey: keyCode) {
                actions.append(KeyAction(keySym: sym, down: false))
            }
            // While Cmd is still held after a Hybrid Cmd->Ctrl key, keep Ctrl
            // active instead of bouncing back to Super (a Super tap can trigger
            // launcher bindings). flagsChanged on Cmd release, or the next
            // keyDown's own mapping, settles the modifiers.
            if modifierFlags.contains(.command),
               activeModifiers.contains(X11KeySym.controlL),
               !activeModifiers.contains(X11KeySym.superL) {
                return actions
            }
            let restored = desiredModifiers(from: modifierFlags, forceCommandAsCtrl: false)
            actions.append(contentsOf: transitionModifiers(to: restored))
            return actions
        }

        let cmdHeld = modifierFlags.contains(.command)
        let baseChar = (charactersIgnoringModifiers ?? characters ?? "").lowercased()
        let useCtrlForCmd: Bool = {
            guard cmdHeld else { return false }
            switch mode {
            case .macToCtrl:
                return true
            case .hybrid:
                return Self.hybridCtrlChars.contains(baseChar)
            case .omarchy, .nativeMac:
                return false
            }
        }()

        let desiredMods = desiredModifiers(from: modifierFlags, forceCommandAsCtrl: useCtrlForCmd)
        var actions = transitionModifiers(to: desiredMods)

        if let sym = resolveKeySym(
            keyCode: keyCode,
            characters: characters,
            charactersIgnoringModifiers: charactersIgnoringModifiers,
            modifierFlags: modifierFlags,
            commandMappedToRemote: cmdHeld
        ) {
            // Suppress macOS key-repeat downs for a key already down remotely:
            // the remote compositor does its own auto-repeat, and a duplicate
            // down with only one matching up is how keys get stuck repeating.
            if pressedKeySymsByKeyCode[keyCode] == nil {
                pressedKeySymsByKeyCode[keyCode] = sym
                actions.append(KeyAction(keySym: sym, down: true))
            }
        }
        return actions
    }

    private func desiredModifiers(from flags: NSEvent.ModifierFlags, forceCommandAsCtrl: Bool) -> Set<UInt32> {
        var set: Set<UInt32> = []
        if flags.contains(.shift) { set.insert(X11KeySym.shiftL) }
        if flags.contains(.control) { set.insert(X11KeySym.controlL) }
        if flags.contains(.option) { set.insert(X11KeySym.altL) }
        if flags.contains(.command) {
            if forceCommandAsCtrl {
                set.insert(X11KeySym.controlL)
            } else {
                set.insert(X11KeySym.superL)
            }
        }
        return set
    }

    private func transitionModifiers(to target: Set<UInt32>) -> [KeyAction] {
        var actions: [KeyAction] = []
        for removed in activeModifiers.subtracting(target).sorted() {
            actions.append(KeyAction(keySym: removed, down: false))
        }
        for added in target.subtracting(activeModifiers).sorted() {
            actions.append(KeyAction(keySym: added, down: true))
        }
        activeModifiers = target
        return actions
    }

    public func resolveKeySym(
        keyCode: UInt16,
        characters: String?,
        charactersIgnoringModifiers: String?,
        modifierFlags: NSEvent.ModifierFlags,
        commandMappedToRemote: Bool
    ) -> UInt32? {
        if let special = Self.specialKeyCodes[keyCode] {
            return special
        }

        // When Ctrl or Cmd is held on macOS, `characters` can contain control chars (\u{01}-\u{1A});
        // `charactersIgnoringModifiers` preserves the actual printable key.
        let useUnmodified = modifierFlags.contains(.control) || commandMappedToRemote || modifierFlags.contains(.option)
        let source = useUnmodified ? (charactersIgnoringModifiers ?? characters) : (characters ?? charactersIgnoringModifiers)
        guard let str = source, let scalar = str.unicodeScalars.first else {
            return nil
        }

        let value = scalar.value
        // With Ctrl/Cmd/Option held, always send the lowercase letter keysym
        // and let the explicit Shift modifier carry the shift. Sending the
        // uppercase keysym makes wayvnc's virtual keyboard consume Shift to
        // select the uppercase level, so e.g. Ctrl+Shift+C arrives as Ctrl+c
        // and terminal copy/paste bindings never fire.
        if useUnmodified && value >= 0x41 && value <= 0x5A {
            return value + 0x20
        }
        if value >= 0x20 && value <= 0x7E {
            return value
        }
        if value == 0x0D || value == 0x0A {
            return X11KeySym.return
        }
        if value == 0x09 {
            return X11KeySym.tab
        }
        if value == 0x7F || value == 0x08 {
            return X11KeySym.backSpace
        }
        if value >= 0x00A0 && value <= 0x00FF {
            return value
        }
        if value > 0xFF {
            return 0x0100_0000 | value
        }
        return nil
    }

    private static let specialKeyCodes: [UInt16: UInt32] = [
        0x24: X11KeySym.return,
        0x4C: X11KeySym.return, // numpad enter
        0x30: X11KeySym.tab,
        0x31: 0x0020,           // space
        0x33: X11KeySym.backSpace,
        0x75: X11KeySym.delete,
        0x35: X11KeySym.escape,
        0x7B: X11KeySym.left,
        0x7C: X11KeySym.right,
        0x7D: X11KeySym.down,
        0x7E: X11KeySym.up,
        0x73: X11KeySym.home,
        0x77: X11KeySym.end,
        0x74: X11KeySym.pageUp,
        0x79: X11KeySym.pageDown,
        0x7A: X11KeySym.f1,
        0x78: X11KeySym.f2,
        0x63: X11KeySym.f3,
        0x76: X11KeySym.f4,
        0x60: X11KeySym.f5,
        0x61: X11KeySym.f6,
        0x62: X11KeySym.f7,
        0x64: X11KeySym.f8,
        0x65: X11KeySym.f9,
        0x6D: X11KeySym.f10,
        0x67: X11KeySym.f11,
        0x6F: X11KeySym.f12
    ]
}
