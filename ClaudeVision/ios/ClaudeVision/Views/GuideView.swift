import SwiftUI

// MARK: - First steps: choose, glasses, permission, talk

struct GuideView: View {
    @ObservedObject var viewModel: SessionViewModel
    var startAt = 0
    /// Ends the guide; true when the person wants to connect a computer next.
    let finish: (Bool) -> Void

    @State private var step = 0
    @State private var keySheet: AssistantKind?
    @State private var showPrivacy = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var selected: AssistantKind { viewModel.config.defaultAssistantKind }

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                VStack(spacing: 24) { page }
                    .padding(.horizontal, 24)
                    .padding(.top, 20)
                    .padding(.bottom, 12)
                    .frame(maxWidth: .infinity)
                    .id(step)
                    .transition(.opacity)
            }
            .scrollBounceBehavior(.basedOnSize)
            footer
                .padding(.horizontal, 24)
                .padding(.bottom, 16)
        }
        .background(Strix.black.ignoresSafeArea())
        .foregroundStyle(Strix.text)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: step)
        .onAppear { step = startAt }
        .sheet(item: $keySheet) { who in
            AssistantSheet(viewModel: viewModel, who: who) { finish(true) }
        }
        .sheet(isPresented: $showPrivacy) {
            NavigationStack { PrivacyView() }.tint(Strix.gold)
        }
    }

    private var header: some View {
        HStack(spacing: 14) {
            Button { Strix.tap(); step -= 1 } label: { RoundIcon(name: "chevron.left") }
                .buttonStyle(PressStyle())
                .opacity(step == 0 ? 0 : 1)
                .disabled(step == 0)
                .accessibilityHidden(step == 0)
                .accessibilityLabel(Text("Volver"))
            HStack(spacing: 6) {
                ForEach(0..<4, id: \.self) { i in
                    Capsule().fill(i <= step ? Strix.gold : Strix.line).frame(height: 5)
                }
            }
            .accessibilityElement()
            .accessibilityLabel(Text("Paso \(step + 1) de 4"))
            Button("Saltar") {
                Strix.tap()
                if step < 2 { step = 2 } else { finish(false) }
            }
                .font(.callout.weight(.medium))
                .foregroundStyle(Strix.muted)
                .frame(minWidth: 44, minHeight: 44)
        }
        .padding(.horizontal, 20)
        .padding(.top, 8)
    }

    @ViewBuilder
    private var page: some View {
        switch step {
        case 0: chooseEye
        case 1: glasses
        case 2: consent
        default: talk
        }
    }

    private func title(_ text: LocalizedStringKey, _ sub: LocalizedStringKey) -> some View {
        VStack(spacing: 8) {
            Text(text).font(.largeTitle.weight(.semibold)).accessibilityAddTraits(.isHeader)
            Text(sub).font(.title3).foregroundStyle(Strix.muted)
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var chooseEye: some View {
        Group {
            ZStack {
                OwlFace(selected: selected, glow: 0.5)
                GeometryReader { geo in
                    let side = geo.size.width
                    ForEach([AssistantKind.chatgpt, .claude]) { who in
                        let p = who == .chatgpt ? OwlFace.leftEye : OwlFace.rightEye
                        Circle().fill(Color.white.opacity(0.001))
                            .frame(width: side * 0.22, height: side * 0.22)
                            .position(x: p.x * side, y: p.y * side)
                            .onTapGesture { pick(who) }
                    }
                }
                .accessibilityHidden(true)
            }
            .frame(maxWidth: 300)
            .clipShape(RoundedRectangle(cornerRadius: 56, style: .continuous))
            title("Toca un ojo", "Cada ojo es un asistente")
            AssistantPicker(selected: selected, pick: pick)
        }
    }

    private func pick(_ who: AssistantKind) {
        Strix.tap()
        viewModel.config.defaultAssistant = who.rawValue
    }

    private var glasses: some View {
        Group {
            bigIcon("eyeglasses", done: viewModel.frameSourceStatus.isConnected)
            title("Ponte las gafas", viewModel.frameSourceStatus.isConnected ? "Ya están conectadas" : "Conéctalas una sola vez")
            if !viewModel.frameSourceStatus.isConnected {
                HStack(spacing: 10) {
                    mini("hand.tap", "Conectar")
                    mini("checkmark.circle", "Acepta en Meta AI")
                    mini("arrow.uturn.left", "Vuelve aquí")
                }
            }
        }
    }

    private var consent: some View {
        Group {
            bigIcon("hand.raised", done: viewModel.hasConsent)
            title("Qué se envía", "Solo cuando preguntas")
            VStack(spacing: 0) {
                sendRow("text.bubble", "Tu pregunta", "y una foto, cuando hace falta ver")
                Divider().overlay(Strix.line)
                sendRow("eye", "Si hablas con Dot", "va a ChatGPT (OpenAI)")
                Divider().overlay(Strix.line)
                sendRow("eye", "Si hablas con Duet", "va a Claude (Anthropic)")
            }
            .strixCard()
            Button("Ver privacidad") { showPrivacy = true }
                .font(.callout.weight(.medium))
                .foregroundStyle(Strix.light)
                .frame(minHeight: 44)
        }
    }

    private var talk: some View {
        Group {
            OwlFace(selected: selected, glow: viewModel.isReady(selected) ? 0.8 : 0)
                .frame(maxWidth: 240)
                .clipShape(RoundedRectangle(cornerRadius: 48, style: .continuous))
            if viewModel.isReady(selected) {
                title("Di «Oye \(selected.nick)»", "y luego tu pregunta")
                Text("«Oye \(selected.nick), ¿qué es esto?»")
                    .font(.title3.weight(.medium))
                    .foregroundStyle(Strix.light)
                    .multilineTextAlignment(.center)
                    .padding(18)
                    .frame(maxWidth: .infinity)
                    .strixCard()
            } else {
                title("Conecta a \(selected.nick)", "Con tu membresía de \(selected.displayName), sin otro pago")
            }
        }
    }

    @ViewBuilder
    private var footer: some View {
        VStack(spacing: 12) {
            switch step {
            case 0:
                Button("Siguiente") { step = 1 }.buttonStyle(GoldButtonStyle())
            case 1:
                if viewModel.frameSourceStatus.isConnected {
                    Button("Siguiente") { step = 2 }.buttonStyle(GoldButtonStyle())
                } else {
                    Button { Task { await viewModel.connectGlasses() } } label: {
                        if case .connecting = viewModel.frameSourceStatus { Text("Conectando…") } else { Text("Conectar") }
                    }
                    .buttonStyle(GoldButtonStyle())
                    Button("Más tarde") { step = 2 }.buttonStyle(LineButtonStyle())
                }
            case 2:
                Button("Acepto") {
                    viewModel.setConsent(true)
                    step = 3
                    Task { await viewModel.open() }
                }
                .buttonStyle(GoldButtonStyle())
                Button("Ahora no") { viewModel.setConsent(false); finish(false) }.buttonStyle(LineButtonStyle())
            default:
                if viewModel.isReady(selected) {
                    Button("Entrar") { finish(false) }.buttonStyle(GoldButtonStyle())
                } else {
                    Button("Conectar") { keySheet = selected }.buttonStyle(GoldButtonStyle())
                    Button("Más tarde") { finish(false) }.buttonStyle(LineButtonStyle())
                }
            }
        }
    }

    // MARK: Pieces

    private func bigIcon(_ name: String, done: Bool) -> some View {
        RoundIcon(name: done ? "checkmark" : name, size: 150, filled: done)
            .padding(.vertical, 16)
            .accessibilityHidden(true)
    }

    private func mini(_ icon: String, _ text: LocalizedStringKey) -> some View {
        VStack(spacing: 10) {
            Image(systemName: icon).font(.title2).foregroundStyle(Strix.gold)
            Text(text).font(.footnote.weight(.medium)).multilineTextAlignment(.center)
        }
        .padding(10)
        .frame(maxWidth: .infinity, minHeight: 104)
        .strixCard(22)
        .accessibilityElement(children: .combine)
    }

    private func sendRow(_ icon: String, _ text: LocalizedStringKey, _ sub: LocalizedStringKey) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon).font(.title3).foregroundStyle(Strix.gold).frame(width: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(text).font(.body.weight(.semibold))
                Text(sub).font(.subheadline).foregroundStyle(Strix.muted)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .accessibilityElement(children: .combine)
    }
}
