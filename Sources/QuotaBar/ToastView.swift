import QuotaCore
import SwiftUI

struct ToastView: View, Equatable {
    let service: ServiceID
    let display: RingDisplay
    let price: Double?
    let checking: Bool
    let notice: String?
    /// Made from the time beforehand, so two toasts that read the same are equal.
    let age: String?

    init(service: ServiceID, display: RingDisplay, price: Double?, checking: Bool, notice: String?, now: Date) {
        self.service = service
        self.display = display
        self.price = price
        self.checking = checking
        self.notice = notice
        age = display.reading.map { Wording.age($0, now: now) }
    }

    nonisolated static func == (one: ToastView, other: ToastView) -> Bool {
        one.service == other.service && one.display == other.display && one.price == other.price
            && one.checking == other.checking && one.notice == other.notice && one.age == other.age
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(service.displayName).font(.system(size: 13, weight: .semibold))
                Spacer(minLength: 16)
                if let price = Wording.price(price) { Text(price).foregroundStyle(.white.opacity(0.7)) }
            }
            if let notice { Text(notice).fontWeight(.medium) }
            if let problem = display.problem {
                Text(problem).foregroundStyle(Color(nsColor: RingLevel.low.color))
            }
            if let reading = display.reading {
                if display.problem != nil { Text("Last known").foregroundStyle(.white.opacity(0.7)) }
                ForEach(Array(reading.windows.enumerated()), id: \.offset) { _, window in
                    VStack(alignment: .leading, spacing: 1) {
                        Text("\(window.label): \(Wording.usage(window))")
                        Text(Wording.reset(window.resetsAt)).foregroundStyle(.white.opacity(0.7))
                    }
                }
                if display.problem == nil && reading.ringFraction == nil {
                    Text("The ring fills once the plan size is known").foregroundStyle(.white.opacity(0.7))
                }
                Text(checking ? "Checking now" : age ?? "")
                    .font(.system(size: 11)).foregroundStyle(.white.opacity(0.7))
            }
        }
        .font(.system(size: 12))
        .monospacedDigit()
        .foregroundStyle(.white)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 13)
        .padding(.vertical, 11)
        .frame(width: 270, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 11).fill(Color(white: 0.09)))
        .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(.white.opacity(0.2), lineWidth: 0.5))
    }
}
