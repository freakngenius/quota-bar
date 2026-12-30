import AppKit
import Combine
import QuotaCore
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let store: UsageStore
    private let accounts: Accounts
    private var bar: NSPanel?
    private var barView: BarView?
    private var toast: NSPanel?
    private var shownToast: ToastView?
    private(set) var toastDraws = 0
    /// The live check runs the real windows without showing them, so it cannot be mistaken for the person's own bar.
    private let unseen: Bool
    private var hovered: RingView?
    private var settings: NSWindow?
    private var watch: AnyCancellable?
    private var watchOptions: AnyCancellable?
    private var watchServices: AnyCancellable?
    private let options: BarOptions
    private var notice: String?
    private var lastTurn: (before: NSRect, after: NSRect)?
    private var open: (URL) -> Void = { NSWorkspace.shared.open($0) }

    init(store: UsageStore, accounts: Accounts, unseen: Bool = false) {
        self.unseen = unseen
        options = BarOptions(store: store)
        self.store = store
        self.accounts = accounts
    }

    private func panel(_ view: NSView, level: NSWindow.Level) -> NSPanel {
        let panel = NSPanel(
            contentRect: view.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = view
        panel.level = level
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        // Moving along the rings hides and shows the toast quickly. A fade in between looks like a flicker.
        panel.animationBehavior = .none
        if unseen { hide(panel) }
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        return panel
    }

    private func hide(_ window: NSWindow) {
        window.alphaValue = 0
        window.ignoresMouseEvents = true
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = editMenu()
        let view = BarView(order: options.shown, vertical: options.vertical, display: store.display)
        view.menu = barMenu()
        view.menu?.delegate = view
        view.onHover = { [weak self] in self?.hover($0) }
        view.onMoved = { [weak self] in
            guard let self, let bar = self.bar else { return }
            self.placeBar(at: bar.frame.origin)
            self.store.preferences.barOrigin = bar.frame.origin
        }
        view.onOpen = { [weak self] in self?.open($0.target) }
        view.onPin = { [weak self] in self?.togglePin() }
        // The real mouse must not take part in the live check.
        if unseen { view.trackingAreas.forEach(view.removeTrackingArea) }
        let bar = panel(view, level: .floating)
        bar.setAccessibilityLabel("Quota Bar")
        self.bar = bar
        barView = view
        placeBar(at: store.preferences.barOrigin)
        applyPin()
        bar.orderFrontRegardless()
        // Published values change after this call, so the work waits for the next turn.
        watchOptions = options.objectWillChange.receive(on: RunLoop.main).sink { [weak self] in self?.applyOptions() }

        watchServices = store.$services.dropFirst().receive(on: RunLoop.main).sink { [weak self] _ in self?.options.reload() }
        watch = store.objectWillChange.receive(on: RunLoop.main).sink { [weak self] in self?.redraw() }
        let center = NotificationCenter.default
        center.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.placeBar(at: self?.store.preferences.barOrigin) }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.store.tick() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            // The mouse can leave a pinned bar without an exit event when the desktop changes.
            MainActor.assumeIsolated {
                guard let self, !self.unseen else { return }
                self.barView?.clearHover()
            }
        }
        DistributedNotificationCenter.default().addObserver(
            forName: Commands.changed(scope), object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.store.reload()
                Task { await self?.accounts.reload() }
            }
        }
        store.start()
        if store.preferences.isFirstLaunch, !CommandLine.arguments.contains("--drive") {
            store.preferences.finishFirstLaunch()
            openSettings()
        }
    }

    /// Keeps the whole bar on a visible screen, for example after a display is unplugged.
    private func placeBar(at saved: CGPoint?) {
        guard let bar, let main = NSScreen.main ?? NSScreen.screens.first else { return }
        let size = bar.frame.size
        let wanted =
            saved
            ?? CGPoint(x: main.visibleFrame.maxX - size.width - 16, y: main.visibleFrame.maxY - size.height - 12)
        let screens = NSScreen.screens
        let index = BarPlacement.screen(for: CGRect(origin: wanted, size: size), in: screens.map(\.frame))
        let area = (index.map { screens[$0] } ?? main).visibleFrame
        bar.setFrameOrigin(BarPlacement.inside(area, origin: wanted, size: size))
    }

    private func applyOptions() {
        guard let bar, let view = barView else { return }
        applyPin()
        let same = view.rings.map(\.service) == options.shown && view.rings.map(\.service.custom) == options.shown.map(\.custom)
        guard view.vertical != options.vertical || !same else { return }
        let old = bar.frame
        let area = (bar.screen ?? NSScreen.main)?.visibleFrame ?? old
        view.arrange(order: options.shown, vertical: options.vertical)
        // Turning back returns the bar to where it was, unless it moved in between.
        let size = view.frame.size
        let back = lastTurn.flatMap { $0.after == old && $0.before.size == size ? $0.before : nil }
        bar.setFrame(back ?? BarPlacement.turned(old, to: size, in: area), display: true)
        bar.invalidateShadow()
        view.onMoved()
        if bar.frame.size != old.size { lastTurn = (old, bar.frame) }
    }

    /// A pinned bar belongs to the desktop in front when it is pinned. macOS offers no way to name a desktop, so after
    /// a restart that is the desktop the app opens on.
    private func applyPin() {
        guard let bar, let view = barView else { return }
        view.pinned = options.pinned
        let wanted: NSWindow.CollectionBehavior =
            options.pinned ? [.managed, .fullScreenAuxiliary] : [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        if bar.collectionBehavior != wanted { bar.collectionBehavior = wanted }
        // The spot must be known after a restart even when the bar was never dragged.
        if options.pinned, store.preferences.barOrigin == nil { store.preferences.barOrigin = bar.frame.origin }
    }

    private func togglePin() {
        options.pinned.toggle()
        applyPin()
        notice = options.pinned ? "Pinned to this desktop" : "Shown on every desktop"
        showToast()
    }

    private func redraw() {
        for ring in barView?.rings ?? [] { ring.display = store.display(ring.service) }
        if hovered != nil { showToast() }
    }

    private func hover(_ ring: RingView?) {
        hovered = ring
        notice = nil
        guard let ring else {
            toast?.orderOut(nil)
            return
        }
        showToast()
        store.hovered(ring.service)
    }

    /// Draws only when something in the toast changed. The store also announces changes of other services.
    private func showToast() {
        guard let ring = hovered, let bar else { return }
        // Until an account has given its first answer there is nothing to tell.
        guard notice != nil || store.states[ring.service] != .waiting else {
            toast?.orderOut(nil)
            return
        }
        let content = ToastView(
            service: ring.service, display: store.display(ring.service), price: store.preferences.price(ring.service),
            checking: store.isRunning(ring.service), notice: notice, now: Date())
        if toast?.isVisible == true, content == shownToast { return }
        let view = NSHostingView(rootView: content)
        // A part of a point would leave a see-through line at the edge.
        let fitting = view.fittingSize
        let size = NSSize(width: fitting.width.rounded(.up), height: fitting.height.rounded(.up))
        view.sizingOptions = []
        view.frame = NSRect(origin: .zero, size: size)
        let toast = self.toast ?? panel(view, level: .popUpMenu)
        self.toast = toast
        toast.ignoresMouseEvents = true
        let area = (bar.screen ?? NSScreen.main)?.visibleFrame ?? .zero
        var origin: CGPoint
        if options.vertical {
            let right = bar.frame.maxX + 6
            let y = bar.frame.minY + ring.frame.midY - size.height / 2
            origin = CGPoint(
                x: right + size.width <= area.maxX ? right : bar.frame.minX - size.width - 6,
                y: min(max(y, area.minY + 4), area.maxY - size.height - 4))
        } else {
            let x = bar.frame.minX + ring.frame.midX - size.width / 2
            let below = bar.frame.minY - size.height - 6
            origin = CGPoint(
                x: min(max(x, area.minX + 4), area.maxX - size.width - 4), y: below >= area.minY ? below : bar.frame.maxY + 6)
        }
        // The size changes first, so the old text is never stretched into the new frame.
        toast.setFrame(NSRect(origin: CGPoint(x: origin.x.rounded(), y: origin.y.rounded()), size: size), display: false)
        toast.contentView = view
        toast.displayIfNeeded()
        toast.invalidateShadow()
        shownToast = content
        toastDraws += 1
        if !toast.isVisible { toast.orderFrontRegardless() }
    }

    private func item(_ title: String, _ action: Selector, _ key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    private func barMenu() -> NSMenu {
        let menu = NSMenu()
        menu.items = [
            item("Refresh now", #selector(refreshLive)),
            .separator(), item("Settings…", #selector(openSettings), ","), .separator(),
            NSMenuItem(title: "Quit Quota Bar", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"),
        ]
        return menu
    }

    /// Without an Edit menu, paste does not work in the key field.
    private func editMenu() -> NSMenu {
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        edit.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let main = NSMenu()
        for menu in [barMenu(), edit] {
            let item = NSMenuItem()
            item.submenu = menu
            main.addItem(item)
        }
        return main
    }

    @objc private func refreshLive() {
        for service in store.active where !service.isDaily { Task { await store.refresh(service) } }
    }

    /// Runs the real windows and mouse handlers without the mouse, then saves pictures and quits.
    func drive(_ folder: URL) async {
        guard let bar, let view = barView else { return }
        func check(_ name: String, _ passed: Bool, _ detail: String = "") {
            print("\(passed ? "PASS" : "FAIL")  \(name)  \(detail)")
        }
        let deadline = Date().addingTimeInterval(40)
        while store.states[.claude] == .waiting || store.states[.chatgpt] == .waiting, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(200))
        }
        print("Bar at \(bar.frame.origin)")
        check("bar floats and has no Dock icon", bar.level == .floating && NSApp.activationPolicy() == .accessory)
        func point(at ring: RingView) {
            view.mouseMoved(
                with: NSEvent.mouseEvent(
                    with: .mouseMoved, location: NSPoint(x: ring.frame.midX, y: ring.frame.midY), modifierFlags: [],
                    timestamp: 0, windowNumber: bar.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0)!)
        }
        func checkToasts(_ kind: String) {
            for ring in view.rings {
                let start = Date()
                point(at: ring)
                let milliseconds = Int(Date().timeIntervalSince(start) * 1000)
                let onScreen = toast.map { panel in NSScreen.screens.contains { $0.visibleFrame.contains(panel.frame) } } ?? false
                let clear = toast.map { !$0.frame.intersects(bar.frame) } ?? false
                check(
                    "\(kind) toast for \(ring.service.displayName)",
                    hovered === ring && toast?.isVisible == true && onScreen && clear && milliseconds < 250, "\(milliseconds) ms")
            }
        }
        check("the check stays out of sight", bar.alphaValue == 0 && bar.ignoresMouseEvents)
        checkToasts("horizontal")
        point(at: view.rings[1])
        let draws = toastDraws
        for _ in 0..<5 {
            redraw()
            store.objectWillChange.send()
        }
        try? await Task.sleep(for: .milliseconds(100))
        check("an unchanged toast is not drawn again", toastDraws == draws && toast?.isVisible == true, "\(toastDraws - draws) times")
        store.accountChanged(.claude)
        point(at: view.rings.first { $0.service == .claude }!)
        check("no toast while an account signs in", store.states[.claude] == .waiting && toast?.isVisible == false)
        let answer = Date().addingTimeInterval(40)
        while store.states[.claude] == .waiting, Date() < answer { try? await Task.sleep(for: .milliseconds(100)) }
        try? await Task.sleep(for: .milliseconds(100))
        check("its toast comes with the first answer", store.states[.claude] != .waiting && toast?.isVisible == true)
        await driveOptions(folder, view, check, checkToasts)
        await driveServices(folder, view, check)
        if let menu = view.menu {
            menu.delegate?.menuWillOpen?(menu)
            point(at: view.rings[0])
            check("menu is not covered by the toast", toast?.isVisible == false)
            menu.delegate?.menuDidClose?(menu)
            point(at: view.rings[1])
            check("toast returns after the menu", toast?.isVisible == true)
        }
        hover(nil)
        check("toast hides", toast?.isVisible == false)
        let home = bar.frame.origin
        placeBar(at: CGPoint(x: 99999, y: -99999))
        check("bar stays on screen", NSScreen.screens.contains { $0.visibleFrame.contains(bar.frame) })
        // Ends the way a drag does. The next launch must open at the printed place.
        placeBar(at: CGPoint(x: home.x + 40, y: home.y + 25))
        view.onMoved()
        print("Bar left at \(bar.frame.origin)")
        openSettings()
        try? await Task.sleep(for: .milliseconds(600))
        check("settings open", settings?.isVisible == true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Report.save(view, scale: 6, to: folder.appending(path: "live-bar.png"))
            if let content = settings?.contentView { try Report.save(content, scale: 2, to: folder.appending(path: "settings.png")) }
        } catch { check("pictures", false) }
        NSApp.terminate(nil)
    }

    /// Direction, order, double-click and Shift-click, ending with the bar as it began.
    private func driveOptions(
        _ folder: URL, _ view: BarView, _ check: (String, Bool, String) -> Void, _ checkToasts: (String) -> Void
    ) async {
        guard let bar else { return }
        func settle() async { try? await Task.sleep(for: .milliseconds(150)) }
        func click(_ ring: RingView, count: Int, _ flags: NSEvent.ModifierFlags = []) {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = NSEvent.mouseEvent(
                    with: type, location: NSPoint(x: ring.frame.midX, y: ring.frame.midY), modifierFlags: flags, timestamp: 0,
                    windowNumber: bar.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 0)!
                if type == .leftMouseDown { view.mouseDown(with: event) } else { view.mouseUp(with: event) }
            }
        }
        let screen = (bar.screen ?? NSScreen.main)!.visibleFrame
        placeBar(at: CGPoint(x: screen.midX, y: screen.midY))
        let start = bar.frame
        options.vertical = true
        await settle()
        let turned = bar.frame.size == NSSize(width: start.height, height: start.width)
        check("bar turns vertical", turned && view.rings[0].frame.minY > view.rings[1].frame.minY, "\(bar.frame.size)")
        checkToasts("vertical")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? Report.save(view, scale: 6, to: folder.appending(path: "vertical-bar.png"))
        options.vertical = false
        await settle()
        check("bar turns back to the same place", bar.frame == start, "")

        options.move(.midjourney, by: -1)
        await settle()
        check("order changes and is saved", view.rings.map(\.service) == store.preferences.barOrder && view.rings[4].service == .midjourney, "")
        options.move(.midjourney, by: 1)
        await settle()

        var opened: [URL] = []
        let real = open
        open = { opened.append($0) }
        for ring in view.rings {
            click(ring, count: 1)
            let early = !opened.isEmpty
            click(ring, count: 2)
            check("double-click opens \(ring.service.displayName)", !early && opened == [ring.service.target], opened.first?.absoluteString ?? "")
            opened = []
        }
        open = real

        do {
            // As after a drag or a menu, when the mouse has not moved again.
            view.clearHover()
            click(view.rings[2], count: 1, .shift)
            check("pinning says so", notice == "Pinned to this desktop" && toast?.isVisible == true, "")
            check("Shift-click pins", options.pinned && !bar.collectionBehavior.contains(.canJoinAllSpaces) && opened.isEmpty, "")
            try? Report.save(view, scale: 6, to: folder.appending(path: "pinned-bar.png"))
            view.clearHover()
            check("toast leaves with the desktop", toast?.isVisible == false, "")
            print("WINDOW \(bar.windowNumber) pinned")
            fflush(stdout)
            try? await Task.sleep(for: .seconds(3))
            click(view.rings[2], count: 1, .shift)
            check("Shift-click again releases", !options.pinned && bar.collectionBehavior.contains(.canJoinAllSpaces), "")
            print("WINDOW \(bar.windowNumber) released")
            fflush(stdout)
            try? await Task.sleep(for: .seconds(3))
        }
    }

    /// Switching services off and on, then adding and removing one, ending with the bar as it began.
    private func driveServices(_ folder: URL, _ view: BarView, _ check: (String, Bool, String) -> Void) async {
        func settle() async { try? await Task.sleep(for: .milliseconds(200)) }
        let width = view.frame.width
        options.setOn(.midjourney, false)
        await settle()
        check("a service that is off leaves the bar", view.rings.count == ServiceID.allCases.count - 1 && view.frame.width == width - 28, "")
        options.setOn(.midjourney, true)
        await settle()
        check("it returns to its place", view.rings.map(\.service) == ServiceID.allCases, "")
        for service in ServiceID.allCases { options.setOn(service, false) }
        await settle()
        check("one service always stays", view.rings.count == 1, "")
        for service in ServiceID.allCases { options.setOn(service, true) }
        await settle()
        do {
            _ = try accounts.add(
                #"Here it is: {"id":"demo","name":"Demo","website":"https://example.com","unit":"tokens","source":"report"}"#)
            await settle()
            let demo = ServiceID(store.preferences.customServices[0])
            check("a pasted definition adds a ring", view.rings.last?.service == demo && view.rings.count == ServiceID.allCases.count + 1, "")
            check("it waits for numbers", store.states[demo] == .needsSetup("Waiting for the first daily report"), "")
            try store.report(demo, #"{"left": 40, "total": 100, "price": 9, "resets_on": null}"#)
            await settle()
            check("a report fills its ring", view.rings.last?.display.fraction == 0.4, "")
            try Report.save(view, scale: 6, to: folder.appending(path: "added-bar.png"))
            accounts.remove(demo)
            await settle()
            check("removing it takes the ring away", view.rings.count == ServiceID.allCases.count && store.preferences.customServices.isEmpty, "")
        } catch { check("adding a subscription", false, "\(error)") }
    }

    @objc private func openSettings() {
        if settings == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(accounts: accounts, store: store, options: options)))
            window.title = "Quota Bar Settings"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            // Opens on the desktop in use instead of switching to the one it was on last.
            window.collectionBehavior = .moveToActiveSpace
            window.center()
            if unseen { hide(window) }
            settings = window
        }
        if unseen {
            settings?.orderFrontRegardless()
            return
        }
        NSApp.activate()
        settings?.makeKeyAndOrderFront(nil)
    }
}

// QUOTABAR_PROFILE keeps test runs away from the real settings and keys.
let profile = ProcessInfo.processInfo.environment["QUOTABAR_PROFILE"].flatMap { $0.isEmpty ? nil : $0 }
let base = "com.kylekesterson.quotabar"
let scope = profile.map { "\(base).\($0)" } ?? base
let secrets = KeychainStore(service: scope)
let preferences = Preferences(suite: profile.map { "\(base).\($0)" })
let transport = WebTransport()
let higgsfield = MCPClient(service: .higgsfield, secrets: secrets, transport: transport)
let polar = MCPClient(service: .polar, secrets: secrets, transport: transport)
let arguments = CommandLine.arguments
// A command or a report ends at once, so it must not start a paid lookup whose answer nobody collects.
let endsAtOnce =
    arguments.count > 1 && (!arguments[1].hasPrefix("-") || !Set(arguments).isDisjoint(with: ["--help", "--diagnose", "--status", "--snapshot"]))
let store = UsageStore(
    readers: [
        .claude: ClaudeReader(), .chatgpt: ChatGPTReader(),
        .elevenlabs: ElevenLabsReader(secrets: secrets, transport: transport),
        .higgsfield: HiggsfieldReader(client: higgsfield, preferences: preferences),
        .polar: PolarPageReader(service: .polar, client: polar, preferences: preferences),
        .midjourney: PolarPageReader(service: .midjourney, client: polar, preferences: preferences),
        .magnific: PolarPageReader(service: .magnific, client: polar, preferences: preferences),
    ],
    lookups: [.higgsfield: PolarPageReader(service: .higgsfield, client: polar, preferences: preferences)],
    startsLookups: !endsAtOnce,
    preferences: preferences,
    makeReader: { service in
        if service.usesPolar { return PolarPageReader(service: service, client: polar, preferences: preferences) }
        return CustomReader(service: service, secrets: secrets, transport: transport, preferences: preferences)
    })

if let code = await Commands.run(Array(arguments.dropFirst()), store: store, secrets: secrets, base: scope) {
    exit(code)
}
if arguments.contains("--diagnose") {
    for (client, tool) in [(higgsfield, "balance"), (polar, "polar_list_tasks")] {
        for line in await client.diagnose(tool: tool) { print(line) }
    }
} else if arguments.contains("--status") {
    await Report.printStatus(store)
} else if let index = arguments.firstIndex(of: "--snapshot"), arguments.indices.contains(index + 1) {
    _ = NSApplication.shared
    await Report.snapshot(store, folder: URL(fileURLWithPath: arguments[index + 1]))
} else {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let delegate = AppDelegate(
        store: store, accounts: Accounts(store: store, secrets: secrets, clients: [.higgsfield: higgsfield, .polar: polar]),
        unseen: arguments.contains("--drive"))
    app.delegate = delegate
    // Needs a test profile, because quitting early could abandon a real paid check.
    if profile != nil, let index = arguments.firstIndex(of: "--drive"), arguments.indices.contains(index + 1) {
        let folder = URL(fileURLWithPath: arguments[index + 1])
        Task {
            try? await Task.sleep(for: .milliseconds(500))
            await delegate.drive(folder)
        }
    }
    app.run()
}
