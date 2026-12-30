import AppKit
import QuotaCore

/// How the bar looks and where it stays. Each change is saved at once.
@MainActor
final class BarOptions: ObservableObject {
    private let preferences: Preferences
    private let store: UsageStore
    @Published var vertical: Bool { didSet { preferences.barVertical = vertical } }
    @Published var pinned: Bool { didSet { preferences.barPinned = pinned } }
    @Published private(set) var order: [ServiceID] { didSet { preferences.barOrder = order } }

    init(store: UsageStore) {
        self.store = store
        preferences = store.preferences
        vertical = preferences.barVertical
        pinned = preferences.barPinned
        order = preferences.barOrder
    }

    /// The services on the bar, in order.
    var shown: [ServiceID] { order.filter(isOn) }
    func isOn(_ service: ServiceID) -> Bool { preferences.isOn(service) }
    func setOn(_ service: ServiceID, _ value: Bool) {
        objectWillChange.send()
        store.setOn(service, value)
    }

    /// Picks up subscriptions and switches that changed outside this object.
    func reload() {
        objectWillChange.send()
        order = preferences.barOrder
    }

    func move(_ service: ServiceID, by step: Int) {
        guard let index = order.firstIndex(of: service), order.indices.contains(index + step) else { return }
        order.swapAt(index, index + step)
    }
}

extension ServiceID {
    /// The installed app, or else the website.
    @MainActor var target: URL {
        appIDs.lazy.compactMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }.first ?? homeURL
    }
}
