import Foundation
import Network

// MARK: - Tokens

/// Counts the tokens each answer reports, on this iPhone only.
/// Neither OpenAI nor Anthropic lets a normal key read the account's balance, so what is
/// "left" is measured against a monthly limit the person sets, never shown as their balance.
@MainActor
final class TokenMeter: ObservableObject {
    static let shared = TokenMeter()

    @Published private(set) var used: [String: Int]
    @Published private(set) var limits: [String: Int]
    private var month: String
    private let defaults = UserDefaults.standard

    static let limitChoices = [50_000, 100_000, 250_000, 500_000, 1_000_000, 2_000_000, 5_000_000]

    private init() {
        used = defaults.dictionary(forKey: "strix.tokens.used") as? [String: Int] ?? [:]
        limits = defaults.dictionary(forKey: "strix.tokens.limits") as? [String: Int] ?? [:]
        month = defaults.string(forKey: "strix.tokens.month") ?? ""
        rollOver()
    }

    func add(_ tokens: Int, for who: AssistantKind) {
        guard tokens > 0 else { return }
        rollOver()
        used[who.rawValue, default: 0] += tokens
        defaults.set(used, forKey: "strix.tokens.used")
    }

    func setLimit(_ limit: Int?, for who: AssistantKind) {
        limits[who.rawValue] = limit
        defaults.set(limits, forKey: "strix.tokens.limits")
    }

    /// The count starts again with each calendar month.
    func rollOver() {
        let parts = Calendar.current.dateComponents([.year, .month], from: Date())
        let now = "\(parts.year ?? 0)-\(parts.month ?? 0)"
        guard now != month else { return }
        month = now
        used = [:]
        defaults.set(now, forKey: "strix.tokens.month")
        defaults.set(used, forKey: "strix.tokens.used")
    }

    func usedTokens(_ who: AssistantKind) -> Int { used[who.rawValue] ?? 0 }
    func limit(_ who: AssistantKind) -> Int? { limits[who.rawValue] }

    func left(_ who: AssistantKind) -> Int? {
        limit(who).map { max(0, $0 - usedTokens(who)) }
    }

    /// 0 to 1, or nil without a limit.
    func leftFraction(_ who: AssistantKind) -> Double? {
        guard let limit = limit(who), limit > 0, let left = left(who) else { return nil }
        return Double(left) / Double(limit)
    }
}

// MARK: - Internet

@MainActor
final class NetworkWatch: ObservableObject {
    static let shared = NetworkWatch()

    /// nil until the first reading.
    @Published private(set) var online: Bool?
    @Published private(set) var onWiFi = false
    private let monitor = NWPathMonitor()

    private init() {
        monitor.pathUpdateHandler = { path in
            let online = path.status == .satisfied
            let wifi = path.usesInterfaceType(.wifi)
            Task { @MainActor in
                NetworkWatch.shared.online = online
                NetworkWatch.shared.onWiFi = wifi
            }
        }
        monitor.start(queue: DispatchQueue(label: "strix.network"))
    }
}
