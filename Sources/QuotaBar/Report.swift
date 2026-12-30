import AppKit
import QuotaCore
import SwiftUI

/// Command line views of the same readings, for checking the app without the screen.
@MainActor
enum Report {
    private static func refreshLive(_ store: UsageStore) async {
        await withTaskGroup(of: Void.self) { group in
            for service in store.active where !service.isDaily { group.addTask { await store.refresh(service) } }
        }
    }

    static func printStatus(_ store: UsageStore) async {
        await refreshLive(store)
        for service in store.active { printStatus(of: service, store) }
    }

    static func printStatus(of service: ServiceID, _ store: UsageStore) {
        let display = store.display(service)
        let ring = display.fraction.map { "\(Int(($0 * 100).rounded()))% left (\(display.level.rawValue))" } ?? "gray"
        print("\(service.displayName): \(ring)")
        if let problem = display.problem { print("  Problem: \(problem)") }
        for window in display.reading?.windows ?? [] {
            print("  \(window.label): \(Wording.usage(window)). \(Wording.reset(window.resetsAt))")
        }
        if let reading = display.reading { print("  \(Wording.age(reading, now: Date()))") }
    }

    static func snapshot(_ store: UsageStore, folder: URL) async {
        await refreshLive(store)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try save(
                BarView(
                    order: store.active, vertical: store.preferences.barVertical, display: store.display), scale: 6, to: folder.appending(path: "bar.png"))
            for service in store.active {
                let view = NSHostingView(
                    rootView: ToastView(
                        service: service, display: store.display(service), price: store.preferences.price(service),
                        checking: false, notice: nil, now: Date()))
                view.frame = NSRect(origin: .zero, size: view.fittingSize)
                try save(view, scale: 2, to: folder.appending(path: "toast-\(service.rawValue).png"))
            }
            print("Saved to \(folder.path)")
        } catch {
            print("Could not save the pictures")
            exit(1)
        }
    }

    static func save(_ view: NSView, scale: Int, to file: URL) throws {
        let size = view.bounds.size
        guard
            let bitmap = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(size.width) * scale, pixelsHigh: Int(size.height) * scale,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0)
        else { throw ReaderError.failed("No bitmap") }
        bitmap.size = size
        view.layoutSubtreeIfNeeded()
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else { throw ReaderError.failed("No picture") }
        try png.write(to: file)
    }
}
