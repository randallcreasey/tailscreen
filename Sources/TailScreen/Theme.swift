import AppKit

// Tailscale-app-inspired dark theme: dark gray sidebar with a subtle gray
// selection (never bright blue — that's only for the selected device card),
// blue line icons in the sidebar, rounded cards with hairline borders,
// green status dots, pill buttons.
enum TSTheme {
    static let background = NSColor(calibratedRed: 0.086, green: 0.086, blue: 0.094, alpha: 1) // #161618
    static let sidebar = NSColor(calibratedRed: 0.137, green: 0.137, blue: 0.145, alpha: 1)    // #232325
    static let sidebarSelection = NSColor(calibratedRed: 0.227, green: 0.227, blue: 0.235, alpha: 1) // #3a3a3c
    static let sidebarIcon = NSColor(calibratedRed: 0.216, green: 0.494, blue: 0.871, alpha: 1)      // #387ede
    static let sidebarText = NSColor(calibratedWhite: 0.98, alpha: 1)
    static let sidebarSecondaryText = NSColor(calibratedWhite: 0.80, alpha: 1)
    static let panel = NSColor(calibratedRed: 0.125, green: 0.125, blue: 0.133, alpha: 1)      // #202022
    static let card = NSColor(calibratedRed: 0.149, green: 0.149, blue: 0.157, alpha: 1)       // #262628
    static let cardHover = NSColor(calibratedRed: 0.173, green: 0.173, blue: 0.180, alpha: 1)
    static let border = NSColor(calibratedWhite: 1, alpha: 0.09)
    static let primaryText = NSColor(calibratedWhite: 0.96, alpha: 1)
    static let secondaryText = NSColor(calibratedWhite: 0.62, alpha: 1)
    static let tertiaryText = NSColor(calibratedWhite: 0.42, alpha: 1)
    static let accent = NSColor(calibratedRed: 0.039, green: 0.518, blue: 1, alpha: 1)         // #0a84ff
    static let green = NSColor(calibratedRed: 0.188, green: 0.820, blue: 0.345, alpha: 1)      // #30d158
    static let pill = NSColor(calibratedWhite: 1, alpha: 0.10)
    static let pillActive = NSColor(calibratedWhite: 1, alpha: 0.22)

    static var darkAppearance: NSAppearance? { NSAppearance(named: .darkAqua) }

    @MainActor static func stylePillButton(_ button: NSButton, fontSize: CGFloat = 12) {
        button.bezelStyle = .rounded
        button.isBordered = true
        button.font = .systemFont(ofSize: fontSize, weight: .medium)
        button.contentTintColor = primaryText
    }

    @MainActor static func label(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular,
                      color: NSColor = primaryText) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = .systemFont(ofSize: size, weight: weight)
        field.textColor = color
        field.lineBreakMode = .byTruncatingTail
        return field
    }
}

/// Background view that fills with a theme color and optionally draws a
/// hairline edge (right edge for the sidebar, bottom for toolbars).
final class ThemedBackgroundView: NSView {
    var fillColor: NSColor = TSTheme.background { didSet { needsDisplay = true } }
    var edge: NSRectEdge? { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        fillColor.setFill()
        bounds.fill()
        guard let edge else { return }
        TSTheme.border.setFill()
        switch edge {
        case .maxX: NSRect(x: bounds.maxX - 1, y: 0, width: 1, height: bounds.height).fill()
        case .minY: NSRect(x: 0, y: 0, width: bounds.width, height: 1).fill()
        case .maxY: NSRect(x: 0, y: bounds.maxY - 1, width: bounds.width, height: 1).fill()
        default: break
        }
    }
}

/// Table row drawn as a rounded card; blue fill when selected, like the
/// selected device in the Tailscale app.
final class CardRowView: NSTableRowView {
    override func drawBackground(in dirtyRect: NSRect) {
        let cardRect = bounds.insetBy(dx: 10, dy: 4)
        let path = NSBezierPath(roundedRect: cardRect, xRadius: 10, yRadius: 10)
        if isSelected {
            TSTheme.accent.setFill()
            path.fill()
        } else {
            TSTheme.card.setFill()
            path.fill()
            TSTheme.border.setStroke()
            path.lineWidth = 1
            path.stroke()
        }
    }

    override func drawSelection(in dirtyRect: NSRect) {
        // Selection is drawn as the card fill in drawBackground.
    }
}
