import Foundation
import AppKit
import TailScreenCore

public final class VNCCanvasView: NSView {
    public var onKeyEvent: ((UInt32, Bool) -> Void)?
    public var onPointerEvent: ((Int, Int, UInt8) -> Void)?

    public let keyMapper: KeyMapper
    public var fitToWindow: Bool = true {
        didSet { updateImagePresentation() }
    }

    private var remoteWidth: Int = 1280
    private var remoteHeight: Int = 800
    private var currentImage: CGImage?
    private var remoteCursor: NSCursor?
    private var buttonMask: UInt8 = 0
    private var trackingArea: NSTrackingArea?

    private let imageLayer = CALayer()

    public init(keyMode: KeyMode) {
        self.keyMapper = KeyMapper(mode: keyMode)
        super.init(frame: NSRect(x: 0, y: 0, width: 1280, height: 800))
        wantsLayer = true
        layer?.backgroundColor = NSColor(white: 0.08, alpha: 1.0).cgColor
        imageLayer.contentsGravity = .resizeAspect
        imageLayer.magnificationFilter = .linear
        imageLayer.minificationFilter = .trilinear
        imageLayer.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
        layer?.addSublayer(imageLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override var acceptsFirstResponder: Bool { true }
    public override var isFlipped: Bool { true }

    public override func layout() {
        super.layout()
        updateImagePresentation()
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.activeInKeyWindow, .mouseMoved, .mouseEnteredAndExited, .cursorUpdate],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    public override func cursorUpdate(with event: NSEvent) {
        if let remoteCursor {
            remoteCursor.set()
        } else {
            NSCursor.arrow.set()
        }
    }

    public func updateFramebuffer(_ image: CGImage, width: Int, height: Int) {
        remoteWidth = max(1, width)
        remoteHeight = max(1, height)
        currentImage = image
        imageLayer.contents = image
        updateImagePresentation()
    }

    public func updateCursor(_ cursor: NSCursor) {
        remoteCursor = cursor
        window?.invalidateCursorRects(for: self)
    }

    public func releaseAllKeys() {
        for action in keyMapper.releaseAll() {
            onKeyEvent?(action.keySym, action.down)
        }
    }

    private func updateImagePresentation() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if fitToWindow {
            imageLayer.frame = bounds
            imageLayer.contentsGravity = .resizeAspect
        } else {
            let w = CGFloat(remoteWidth)
            let h = CGFloat(remoteHeight)
            let x = max(0, (bounds.width - w) * 0.5)
            let y = max(0, (bounds.height - h) * 0.5)
            imageLayer.frame = CGRect(x: x, y: y, width: w, height: h)
            imageLayer.contentsGravity = .resize
        }
        CATransaction.commit()
    }

    private func displayedImageRect() -> CGRect {
        if !fitToWindow {
            return imageLayer.frame
        }
        let bw = bounds.width
        let bh = bounds.height
        guard bw > 0, bh > 0, remoteWidth > 0, remoteHeight > 0 else { return bounds }
        let scale = min(bw / CGFloat(remoteWidth), bh / CGFloat(remoteHeight))
        let dw = CGFloat(remoteWidth) * scale
        let dh = CGFloat(remoteHeight) * scale
        return CGRect(x: (bw - dw) * 0.5, y: (bh - dh) * 0.5, width: dw, height: dh)
    }

    private func remoteCoordinates(for event: NSEvent) -> (Int, Int) {
        let pt = convert(event.locationInWindow, from: nil)
        let rect = displayedImageRect()
        guard rect.width > 0, rect.height > 0 else { return (0, 0) }
        let rx = Int(((pt.x - rect.minX) / rect.width) * CGFloat(remoteWidth))
        let ry = Int(((pt.y - rect.minY) / rect.height) * CGFloat(remoteHeight))
        return (
            max(0, min(remoteWidth - 1, rx)),
            max(0, min(remoteHeight - 1, ry))
        )
    }

    // MARK: - Keyboard Forwarding

    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self else {
            return super.performKeyEquivalent(with: event)
        }
        // Only let Ctrl+Cmd+F toggle full screen for TailScreen itself
        if event.type == .keyDown,
           event.modifierFlags.contains(.command),
           event.modifierFlags.contains(.control),
           event.charactersIgnoringModifiers?.lowercased() == "f" {
            return super.performKeyEquivalent(with: event)
        }
        // Cmd+H (Hide) and Cmd+Option+H (Hide Others) stay local, standard
        // macOS app shortcuts, even mid-session. Cmd+Shift+H still forwards.
        if event.type == .keyDown,
           event.modifierFlags.contains(.command),
           !event.modifierFlags.contains(.control),
           !event.modifierFlags.contains(.shift),
           event.charactersIgnoringModifiers?.lowercased() == "h" {
            return super.performKeyEquivalent(with: event)
        }
        // AppKit does not deliver a keyUp for a keyDown consumed as a key
        // equivalent (Cmd+V etc.), so synthesize the matching up here or the
        // key stays down on the remote and auto-repeats forever ("vgvgvg…").
        // If a real keyUp does arrive later, the mapper has nothing pressed
        // for that keyCode and it is a harmless no-op.
        let handled = forwardKeyEvent(event)
        if handled && event.type == .keyDown {
            let upActions = keyMapper.handleKeyEvent(
                keyCode: event.keyCode,
                characters: event.characters,
                charactersIgnoringModifiers: event.charactersIgnoringModifiers,
                modifierFlags: event.modifierFlags,
                down: false
            )
            for action in upActions {
                onKeyEvent?(action.keySym, action.down)
            }
        }
        return handled
    }

    public override func keyDown(with event: NSEvent) {
        _ = forwardKeyEvent(event)
    }

    public override func keyUp(with event: NSEvent) {
        _ = forwardKeyEvent(event)
    }

    public override func flagsChanged(with event: NSEvent) {
        let actions = keyMapper.handleFlagsChanged(modifierFlags: event.modifierFlags)
        for action in actions {
            onKeyEvent?(action.keySym, action.down)
        }
    }

    @discardableResult
    public func forwardKeyEvent(_ event: NSEvent) -> Bool {
        let down = (event.type == .keyDown)
        let actions = keyMapper.handleKeyEvent(
            keyCode: event.keyCode,
            characters: event.characters,
            charactersIgnoringModifiers: event.charactersIgnoringModifiers,
            modifierFlags: event.modifierFlags,
            down: down
        )
        for action in actions {
            onKeyEvent?(action.keySym, action.down)
        }
        return !actions.isEmpty || event.modifierFlags.contains(.command)
    }

    // MARK: - Mouse Forwarding

    public override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        buttonMask |= (1 << 0)
        sendPointer(event)
    }

    public override func mouseUp(with event: NSEvent) {
        buttonMask &= ~(1 << 0)
        sendPointer(event)
    }

    public override func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        buttonMask |= (1 << 2)
        sendPointer(event)
    }

    public override func rightMouseUp(with event: NSEvent) {
        buttonMask &= ~(1 << 2)
        sendPointer(event)
    }

    public override func otherMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        buttonMask |= (1 << 1)
        sendPointer(event)
    }

    public override func otherMouseUp(with event: NSEvent) {
        buttonMask &= ~(1 << 1)
        sendPointer(event)
    }

    public override func mouseMoved(with event: NSEvent) {
        sendPointer(event)
    }

    public override func mouseDragged(with event: NSEvent) {
        sendPointer(event)
    }

    public override func rightMouseDragged(with event: NSEvent) {
        sendPointer(event)
    }

    public override func otherMouseDragged(with event: NSEvent) {
        sendPointer(event)
    }

    public override func scrollWheel(with event: NSEvent) {
        let (rx, ry) = remoteCoordinates(for: event)
        let dy = event.scrollingDeltaY
        let dx = event.scrollingDeltaX
        if abs(dy) > 0.1 {
            let bit: UInt8 = dy > 0 ? (1 << 3) : (1 << 4)
            onPointerEvent?(rx, ry, buttonMask | bit)
            onPointerEvent?(rx, ry, buttonMask)
        }
        if abs(dx) > 0.1 {
            let bit: UInt8 = dx > 0 ? (1 << 5) : (1 << 6)
            onPointerEvent?(rx, ry, buttonMask | bit)
            onPointerEvent?(rx, ry, buttonMask)
        }
    }

    private func sendPointer(_ event: NSEvent) {
        let (rx, ry) = remoteCoordinates(for: event)
        onPointerEvent?(rx, ry, buttonMask)
    }
}
