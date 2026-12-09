import Foundation
import AppKit
import ApplicationServices
import CoreGraphics

@MainActor
public final class SystemKeyInterceptor {
    public static let shared = SystemKeyInterceptor()

    public var onInterceptedEvent: ((NSEvent) -> Bool)?

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    public private(set) var isRunning = false

    private init() {}

    public static func hasAccessibilityPermission(prompt: Bool = false) -> Bool {
        let key = "AXTrustedCheckOptionPrompt" as CFString
        let opts = [key: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(opts)
    }

    public func startIfPermitted(prompt: Bool = false) -> Bool {
        if isRunning { return true }
        guard Self.hasAccessibilityPermission(prompt: prompt) else {
            return false
        }

        let mask = (CGEventMask(1) << CGEventType.keyDown.rawValue)
            | (CGEventMask(1) << CGEventType.keyUp.rawValue)

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, cgEvent, refcon in
                guard let refcon else { return Unmanaged.passUnretained(cgEvent) }
                let interceptor = Unmanaged<SystemKeyInterceptor>.fromOpaque(refcon).takeUnretainedValue()
                return interceptor.handleCGEvent(type: type, cgEvent: cgEvent)
            },
            userInfo: refcon
        ) else {
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.eventTap = tap
        self.runLoopSource = source
        self.isRunning = true
        return true
    }

    public func stop() {
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        runLoopSource = nil
        eventTap = nil
        isRunning = false
    }

    private func handleCGEvent(type: CGEventType, cgEvent: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(cgEvent)
        }

        guard type == .keyDown || type == .keyUp else {
            return Unmanaged.passUnretained(cgEvent)
        }

        // Only intercept global system combos when TailScreen is active and a VNC view handles it.
        guard NSApp.isActive else {
            return Unmanaged.passUnretained(cgEvent)
        }

        let flags = cgEvent.flags
        let keyCode = cgEvent.getIntegerValueField(.keyboardEventKeycode)
        let isCmd = flags.contains(.maskCommand)

        // Intercept macOS-reserved Cmd shortcuts: Tab (48), Space (49), H (4), Q (12), W (13), M (46)
        let reservedCmdKeyCodes: Set<Int64> = [48, 49, 4, 12, 13, 46]
        guard isCmd && reservedCmdKeyCodes.contains(keyCode) else {
            return Unmanaged.passUnretained(cgEvent)
        }

        if let nsEvent = NSEvent(cgEvent: cgEvent),
           let handler = onInterceptedEvent,
           handler(nsEvent) {
            return nil
        }

        return Unmanaged.passUnretained(cgEvent)
    }
}
