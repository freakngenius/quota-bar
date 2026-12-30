import AppKit
import QuotaCore

@MainActor
enum Logo {
    private static var cache: [ServiceID: NSImage] = [:]

    static func image(_ service: ServiceID) -> NSImage? {
        if let custom = service.custom { return Logo.custom(custom) }
        if let cached = cache[service] { return cached }
        // The app bundle keeps logos in Resources. A plain `swift run` finds them in the package bundle.
        let folders = [Bundle.main.resourceURL?.appending(path: "Logos"), packageFolder].compactMap { $0 }
        for folder in folders {
            for type in ["svg", "png"] {
                guard let image = NSImage(contentsOf: folder.appending(path: "\(service.rawValue).\(type)")) else { continue }
                let result = type == "svg" ? white(image) : image
                cache[service] = result
                return result
            }
        }
        return nil
    }

    private static func custom(_ service: CustomService) -> NSImage {
        if let data = service.icon, let image = NSImage(data: data), image.isValid {
            // Drawings are shown in white like the built-in logos. Pictures keep their colors.
            return image.representations.contains { $0 is NSBitmapImageRep } ? image : white(image)
        }
        return NSImage(size: NSSize(width: 10, height: 10), flipped: false) { rect in
            let letter = NSAttributedString(
                string: service.name.prefix(1).uppercased(),
                attributes: [.font: NSFont.systemFont(ofSize: 10, weight: .bold), .foregroundColor: NSColor.white])
            let size = letter.size()
            letter.draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2))
            return true
        }
    }

    private static var packageFolder: URL? {
        Bundle.main.executableURL?.deletingLastPathComponent().appending(path: "QuotaBar_QuotaBar.bundle/Logos")
    }

    private static func white(_ image: NSImage) -> NSImage {
        NSImage(size: NSSize(width: 10, height: 10), flipped: false) { rect in
            image.draw(in: rect)
            NSColor.white.set()
            rect.fill(using: .sourceIn)
            return true
        }
    }
}

extension RingLevel {
    var color: NSColor {
        switch self {
        case .good: NSColor(srgbRed: 0.36, green: 0.79, blue: 0.65, alpha: 1)
        case .low: NSColor(srgbRed: 0.94, green: 0.62, blue: 0.15, alpha: 1)
        case .critical: NSColor(srgbRed: 0.94, green: 0.36, blue: 0.36, alpha: 1)
        case .unknown: NSColor(white: 0.45, alpha: 1)
        }
    }
}

@MainActor
final class RingView: NSView {
    let service: ServiceID
    private let logo: NSImage?
    var display: RingDisplay {
        didSet {
            guard display != oldValue else { return }
            needsDisplay = true
            describe()
        }
    }

    init(service: ServiceID, display: RingDisplay) {
        self.service = service
        logo = Logo.image(service)
        self.display = display
        super.init(frame: NSRect(x: 0, y: 0, width: 22, height: 22))
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        describe()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Not used") }

    private func describe() {
        let status = display.fraction.map { "\(Int(($0 * 100).rounded()))% left" } ?? display.problem ?? "Remaining share not known"
        setAccessibilityLabel("\(service.displayName), \(status)")
    }

    override func draw(_ dirtyRect: NSRect) {
        let center = NSPoint(x: bounds.midX, y: bounds.midY)
        let track = NSBezierPath()
        track.appendArc(withCenter: center, radius: 9.75, startAngle: 0, endAngle: 360)
        track.lineWidth = 2
        NSColor(white: 1, alpha: 0.16).setStroke()
        track.stroke()

        if let fraction = display.fraction, fraction > 0 {
            let arc = NSBezierPath()
            arc.appendArc(
                withCenter: center, radius: 9.75, startAngle: 90, endAngle: 90 - 360 * max(0.02, fraction), clockwise: true)
            arc.lineWidth = 2
            arc.lineCapStyle = .round
            display.level.color.setStroke()
            arc.stroke()
        }
        let muted = display.fraction == nil && display.problem != nil
        logo?.draw(
            in: NSRect(x: center.x - 5, y: center.y - 5, width: 10, height: 10), from: .zero, operation: .sourceOver,
            fraction: muted ? 0.45 : 1)
    }
}

@MainActor
final class BarView: NSView, NSMenuDelegate {
    private(set) var rings: [RingView]
    private(set) var vertical = false
    var pinned = false {
        didSet { layer?.borderColor = (pinned ? NSColor.black : NSColor(white: 1, alpha: 0.2)).cgColor }
    }
    var onHover: (RingView?) -> Void = { _ in }
    var onMoved: () -> Void = {}
    var onOpen: (ServiceID) -> Void = { _ in }
    var onPin: () -> Void = {}
    private let display: (ServiceID) -> RingDisplay
    private var hovered: RingView?
    private var grab: (mouse: NSPoint, origin: NSPoint)?
    private var dragged = false
    private var menuOpen = false

    init(order: [ServiceID], vertical: Bool, display: @escaping (ServiceID) -> RingDisplay) {
        self.display = display
        rings = []
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor(white: 0.09, alpha: 0.96).cgColor
        layer?.cornerRadius = 16
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor(white: 1, alpha: 0.2).cgColor
        arrange(order: order, vertical: vertical)
        addTrackingArea(
            NSTrackingArea(
                rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Not used") }

    /// Left to right, or top to bottom. Changes the size of the view.
    func arrange(order: [ServiceID], vertical: Bool) {
        clearHover()
        self.vertical = vertical
        let old = rings
        // A changed definition can bring a new name or logo, so its ring is made again.
        rings = order.map { service in
            old.first { $0.service == service && $0.service.custom == service.custom } ?? RingView(service: service, display: display(service))
        }
        for ring in old where !rings.contains(ring) { ring.removeFromSuperview() }
        let length = 7 * 2 + 22 * CGFloat(rings.count) + 6 * CGFloat(rings.count - 1)
        setFrameSize(vertical ? NSSize(width: 32, height: length) : NSSize(width: length, height: 32))
        for (index, ring) in rings.enumerated() {
            let along = 7 + CGFloat(index) * 28
            ring.setFrameOrigin(vertical ? NSPoint(x: 5, y: length - along - 22) : NSPoint(x: along, y: 5))
            // Adding again also puts the rings in reading order for VoiceOver.
            addSubview(ring)
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func ring(at event: NSEvent) -> RingView? {
        let point = convert(event.locationInWindow, from: nil)
        return rings.first { $0.frame.insetBy(dx: vertical ? -5 : -3, dy: vertical ? -3 : -5).contains(point) }
    }

    private func setHovered(_ ring: RingView?) {
        // The toast sits above menus, so it stays away while the right-click menu is open.
        let ring = menuOpen ? nil : ring
        guard ring !== hovered else { return }
        hovered = ring
        onHover(ring)
    }

    func menuWillOpen(_ menu: NSMenu) {
        menuOpen = true
        setHovered(nil)
    }
    func menuDidClose(_ menu: NSMenu) { menuOpen = false }

    func clearHover() { setHovered(nil) }

    override func mouseEntered(with event: NSEvent) { setHovered(ring(at: event)) }
    override func mouseMoved(with event: NSEvent) { setHovered(ring(at: event)) }
    override func mouseExited(with event: NSEvent) { setHovered(nil) }

    override func mouseDown(with event: NSEvent) {
        grab = window.map { (NSEvent.mouseLocation, $0.frame.origin) }
        dragged = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let grab, let window else { return }
        let mouse = NSEvent.mouseLocation
        let (dx, dy) = (mouse.x - grab.mouse.x, mouse.y - grab.mouse.y)
        if !dragged && hypot(dx, dy) < 3 { return }
        dragged = true
        // Pinned means it stays on its spot too.
        if pinned { return }
        setHovered(nil)
        window.setFrameOrigin(NSPoint(x: grab.origin.x + dx, y: grab.origin.y + dy))
    }

    override func mouseUp(with event: NSEvent) {
        defer { grab = nil }
        if dragged {
            if !pinned { onMoved() }
        } else if event.modifierFlags.contains(.shift) {
            // Only the first click counts, so a double click does not pin and release again.
            if event.clickCount == 1 {
                setHovered(ring(at: event))
                onPin()
            }
        } else if event.clickCount == 2, let ring = ring(at: event) {
            onOpen(ring.service)
        }
    }
}
