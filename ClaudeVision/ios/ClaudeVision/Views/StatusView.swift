import SwiftUI

// MARK: - Status: battery, tokens and connection

struct StatusView: View {
    @ObservedObject var viewModel: SessionViewModel
    @Binding var path: [StrixRoute]
    @ObservedObject private var tokens = TokenMeter.shared
    @ObservedObject private var network = NetworkWatch.shared

    init(viewModel: SessionViewModel, path: Binding<[StrixRoute]>) {
        self.viewModel = viewModel
        _path = path
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                battery
                HStack(alignment: .top, spacing: 12) {
                    tokenCard(.chatgpt)
                    tokenCard(.claude)
                }
                Text("Strix cuenta los tokens que usas en este iPhone cada mes. No es el saldo de tu cuenta.")
                    .font(.footnote).foregroundStyle(Strix.muted).multilineTextAlignment(.center)
                connection
                Button { path.append(.test) } label: { Label("Probar", systemImage: "waveform.path.ecg") }
                    .buttonStyle(LineButtonStyle())
                Button { path.append(.faults) } label: { Label("Fallos", systemImage: "exclamationmark.bubble") }
                    .buttonStyle(LineButtonStyle())
            }
            .padding(20)
        }
        .strixScreen("Estado")
        .onAppear { tokens.rollOver() }
    }

    // MARK: Battery

    private var battery: some View {
        VStack(spacing: 14) {
            Gauge270(fraction: viewModel.glassesBattery.map { Double($0) / 100 },
                     color: Strix.level(viewModel.glassesBattery.map { Double($0) / 100 })) {
                VStack(spacing: 4) {
                    Image(systemName: viewModel.glassesCharging ? "bolt.fill" : "eyeglasses")
                        .font(.title2).foregroundStyle(Strix.gold)
                    Text(verbatim: viewModel.glassesBattery.map { "\($0)%" } ?? "—")
                        .font(.system(size: 44, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                }
            }
            .frame(width: 190, height: 190)
            Text(batteryText).font(.callout).foregroundStyle(Strix.muted)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 22)
        .strixCard()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Batería de las gafas"))
        .accessibilityValue(Text(verbatim: viewModel.glassesBattery.map { "\($0)%" } ?? String(localized: "Sin dato")))
    }

    private var batteryText: LocalizedStringKey {
        guard let level = viewModel.glassesBattery else { return "Conecta las gafas para ver su batería" }
        if viewModel.glassesCharging { return "Cargando" }
        return level <= 15 ? "Cárgalas pronto" : "Batería de las gafas"
    }

    // MARK: Tokens

    private func tokenCard(_ who: AssistantKind) -> some View {
        let throughPC = who == .claude && viewModel.isConnected
        return VStack(spacing: 10) {
            Text(verbatim: who.nick).font(.headline)
            Gauge270(fraction: tokens.leftFraction(who), color: Strix.level(tokens.leftFraction(who)), line: 9) {
                VStack(spacing: 0) {
                    Text(verbatim: (tokens.left(who) ?? tokens.usedTokens(who)).formatted(.number.notation(.compactName)))
                        .font(.system(.title3, design: .rounded).weight(.semibold))
                        .monospacedDigit().minimumScaleFactor(0.6).lineLimit(1)
                    Text(tokens.limit(who) == nil ? "usados" : "quedan")
                        .font(.caption).foregroundStyle(Strix.muted)
                }
                .padding(.horizontal, 16)
            }
            .frame(width: 108, height: 108)
            .accessibilityElement(children: .combine)
            Menu {
                ForEach(TokenMeter.limitChoices, id: \.self) { choice in
                    Button { tokens.setLimit(choice, for: who) } label: { Text(verbatim: choice.formatted()) }
                }
                Button("Sin límite") { tokens.setLimit(nil, for: who) }
            } label: {
                Text(tokens.limit(who) == nil ? "Poner límite" : "Cambiar límite")
                    .font(.subheadline.weight(.medium)).foregroundStyle(Strix.light)
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            Link(destination: balancePage(who)) {
                Label("Ver uso", systemImage: "arrow.up.right")
                    .font(.subheadline.weight(.medium)).foregroundStyle(Strix.gold)
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            if throughPC {
                Text("Sin contar lo de tu PC").font(.caption).foregroundStyle(Strix.muted).multilineTextAlignment(.center)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity)
        .strixCard()
    }

    private func balancePage(_ who: AssistantKind) -> URL {
        if who == .chatgpt && viewModel.planReady { return ChatGPTAccount.usagePage }
        if who == .claude && viewModel.isConnected { return URL(string: "https://claude.ai/settings/usage")! }
        return URL(string: who == .chatgpt
            ? "https://platform.openai.com/settings/organization/billing/overview"
            : "https://platform.claude.com/settings/billing")!
    }

    // MARK: Connection

    private var connection: some View {
        VStack(spacing: 0) {
            row(network.onWiFi || network.online != true ? "wifi" : "antenna.radiowaves.left.and.right", "Internet",
                internetText, internetColor)
            Divider().overlay(Strix.line)
            Button { if !viewModel.frameSourceStatus.isConnected { viewModel.reconnectGlasses() } } label: {
                row("eyeglasses", "Gafas", glassesText, glassesColor)
            }
            .buttonStyle(PressStyle())
            Divider().overlay(Strix.line)
            row("camera", "Cámara",
                cameraText, cameraColor)
            Divider().overlay(Strix.line)
            Button { path.append(.computer) } label: {
                row("desktopcomputer", "PC o servidor", viewModel.isConnected ? "Conectado" : "Para Duet", viewModel.isConnected ? Strix.good : Strix.muted)
            }
            .buttonStyle(PressStyle())
        }
        .padding(.horizontal, 18)
        .strixCard()
    }

    private var internetText: LocalizedStringKey {
        guard let online = network.online else { return "Comprobando…" }
        return online ? "Conectado" : "Sin conexión"
    }

    private var internetColor: Color {
        guard let online = network.online else { return Strix.gold }
        return online ? Strix.good : Strix.bad
    }

    /// The camera only counts as ready while the glasses are connected.
    private var cameraText: LocalizedStringKey {
        if viewModel.config.cameraOff { return "Apagada" }
        if viewModel.cameraProblem != nil { return "En pausa" }
        if !viewModel.frameSourceStatus.isConnected { return "Sin gafas" }
        return viewModel.glassesCameraOn ? "Mirando" : "Lista"
    }

    private var cameraColor: Color {
        if viewModel.config.cameraOff { return Strix.muted }
        if viewModel.cameraProblem != nil { return Strix.bad }
        return viewModel.frameSourceStatus.isConnected ? Strix.good : Strix.muted
    }

    private var glassesText: LocalizedStringKey {
        switch viewModel.frameSourceStatus {
        case .connected: return "Conectadas"
        case .connecting: return "Conectando…"
        default: return "Toca para conectar"
        }
    }

    private var glassesColor: Color {
        switch viewModel.frameSourceStatus {
        case .connected: return Strix.good
        case .connecting: return Strix.gold
        default: return Strix.bad
        }
    }

    private func row(_ icon: String, _ name: LocalizedStringKey, _ value: LocalizedStringKey, _ color: Color) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon).foregroundStyle(Strix.gold).frame(width: 28)
            Text(name).font(.body.weight(.medium)).foregroundStyle(Strix.text)
            Spacer()
            Text(value).font(.callout).foregroundStyle(Strix.muted)
            Circle().fill(color).frame(width: 9, height: 9).accessibilityHidden(true)
        }
        .frame(minHeight: 54)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Gauges

/// A ring open at the bottom that fills with what is left. Empty track when unknown.
struct Gauge270<Label: View>: View {
    let fraction: Double?
    let color: Color
    var line: CGFloat = 13
    @ViewBuilder let label: Label
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            ring(1).stroke(Strix.line, style: StrokeStyle(lineWidth: line, lineCap: .round))
            if let fraction, fraction > 0 {
                ring(min(1, fraction)).stroke(color, style: StrokeStyle(lineWidth: line, lineCap: .round))
            }
            label
        }
        .padding(line / 2)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.5), value: fraction)
    }

    private func ring(_ part: Double) -> some Shape {
        Circle().trim(from: 0, to: 0.75 * part).rotation(.degrees(135))
    }
}

/// A small battery that fills with its real level.
struct BatteryGlyph: View {
    let fraction: Double
    let color: Color

    var body: some View {
        HStack(spacing: 1.5) {
            RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                .strokeBorder(Strix.muted, lineWidth: 1.3)
                .frame(width: 27, height: 14)
                .overlay(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous).fill(color)
                        .frame(width: max(2, 22 * min(1, fraction)), height: 9)
                        .padding(.leading, 2.5)
                }
            Capsule().fill(Strix.muted).frame(width: 2, height: 5)
        }
        .accessibilityHidden(true)
    }
}

extension Strix {
    /// Green, gold or red by how much is left.
    static func level(_ fraction: Double?) -> Color {
        guard let fraction else { return muted }
        return fraction <= 0.15 ? bad : fraction <= 0.35 ? gold : good
    }
}
