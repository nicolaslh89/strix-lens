import Foundation
import MetricKit
import SwiftUI

// MARK: - Faults, to copy and send

/// The last problems Strix had, on this iPhone only, so the person can copy them and tell us.
/// Never what was said, photos, keys or server addresses: only which part failed and how.
@MainActor
final class FaultLog: NSObject, ObservableObject {
    static let shared = FaultLog()

    struct Entry: Codable, Identifiable {
        var id = UUID()
        var date = Date()
        var part: String
        var text: String
        var times = 1
    }

    @Published private(set) var entries: [Entry]
    private static let key = "strix.faults"
    private static let most = 60

    private override init() {
        entries = UserDefaults.standard.data(forKey: Self.key)
            .flatMap { try? JSONDecoder().decode([Entry].self, from: $0) } ?? []
        super.init()
    }

    /// iOS hands over crash reports on a later launch, usually within a day.
    func watchCrashes() { MXMetricManager.shared.add(self) }

    /// Can be called from anywhere.
    nonisolated static func note(_ part: String, _ text: String) {
        Task { @MainActor in shared.add(part, text) }
    }

    private func add(_ part: String, _ raw: String) {
        let text = Self.clean(raw)
        guard !text.isEmpty else { return }
        if let last = entries.first, last.part == part, last.text == text {
            entries[0].times += 1
            entries[0].date = Date()
        } else {
            entries.insert(Entry(part: part, text: text), at: 0)
            if entries.count > Self.most { entries.removeLast(entries.count - Self.most) }
        }
        save()
    }

    func clear() {
        entries = []
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(entries) { UserDefaults.standard.set(data, forKey: Self.key) }
    }

    /// Takes out addresses, emails and anything that looks like a key.
    nonisolated static func clean(_ raw: String) -> String {
        var text = raw
        for pattern in ["[a-z]+://\\S+", "\\S+@\\S+", "\\b\\d{1,3}(\\.\\d{1,3}){3}\\b(:\\d+)?",
                        "\\b[\\w-]+(\\.[\\w-]+)*\\.(com|net|org|space|local|io|dev)\\b\\S*", "[A-Za-z0-9_-]{20,}"] {
            text = text.replacingOccurrences(of: pattern, with: "···", options: [.regularExpression, .caseInsensitive])
        }
        return String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
    }

    /// Plain text to paste in a message.
    var report: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "?"
        let build = info["CFBundleVersion"] as? String ?? "?"
        let system = ProcessInfo.processInfo.operatingSystemVersion
        let stamp = DateFormatter()
        stamp.dateFormat = "dd/MM HH:mm:ss"
        let lines = entries.map { "\(stamp.string(from: $0.date)) [\($0.part)] \($0.text)\($0.times > 1 ? " ×\($0.times)" : "")" }
        return (["Strix \(version) (\(build)), iOS \(system.majorVersion).\(system.minorVersion)"] + lines).joined(separator: "\n")
    }
}

extension FaultLog: MXMetricManagerSubscriber {
    nonisolated func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for crash in payloads.flatMap({ $0.crashDiagnostics ?? [] }) {
            let why = [crash.terminationReason,
                       crash.exceptionType.map { "excepción \($0)" },
                       crash.signal.map { "señal \($0)" }].compactMap { $0 }.joined(separator: ", ")
            FaultLog.note("cierre", "versión \(crash.applicationVersion): \(why.isEmpty ? "sin motivo" : why)")
        }
    }
}

struct FaultsView: View {
    @ObservedObject private var log = FaultLog.shared
    @State private var copied = false

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                if log.entries.isEmpty {
                    RoundIcon(name: "checkmark", size: 110, filled: true).padding(.top, 40).accessibilityHidden(true)
                    Text("Sin fallos").font(.title2.weight(.semibold))
                } else {
                    Button {
                        UIPasteboard.general.string = log.report
                        copied = true
                        UINotificationFeedbackGenerator().notificationOccurred(.success)
                    } label: { Label(copied ? "Copiado" : "Copiar informe", systemImage: copied ? "checkmark" : "doc.on.doc") }
                        .buttonStyle(GoldButtonStyle())
                    ForEach(log.entries) { entry in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(verbatim: entry.part.capitalized).font(.headline).foregroundStyle(Strix.gold)
                                Spacer()
                                Text(entry.date, format: .dateTime.day().month().hour().minute())
                                    .font(.footnote).foregroundStyle(Strix.muted)
                            }
                            Text(verbatim: entry.times > 1 ? "\(entry.text) ×\(entry.times)" : entry.text).font(.callout)
                        }
                        .padding(16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .strixCard(20)
                        .accessibilityElement(children: .combine)
                    }
                    Button("Borrar la lista") { log.clear(); copied = false }
                        .foregroundStyle(Strix.muted).frame(minHeight: 44)
                }
                Text("Se queda en este iPhone. No incluye lo que dices, tus fotos ni tus claves.")
                    .font(.footnote).foregroundStyle(Strix.muted).multilineTextAlignment(.center)
            }
            .padding(20)
        }
        .strixScreen("Fallos")
    }
}
