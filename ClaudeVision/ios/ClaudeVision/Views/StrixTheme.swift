import SwiftUI

// MARK: - Black and gold

enum Strix {
    static let black = Color(red: 8/255, green: 8/255, blue: 10/255)
    static let panel = Color(red: 21/255, green: 21/255, blue: 24/255)
    static let line = Color(red: 44/255, green: 42/255, blue: 37/255)
    static let gold = Color(red: 227/255, green: 176/255, blue: 75/255)
    static let light = Color(red: 247/255, green: 222/255, blue: 154/255)
    static let bronze = Color(red: 124/255, green: 98/255, blue: 49/255)
    static let amber = Color(red: 43/255, green: 36/255, blue: 22/255)
    static let text = Color(red: 245/255, green: 240/255, blue: 228/255)
    static let muted = Color(red: 171/255, green: 164/255, blue: 147/255)
    static let ink = Color(red: 23/255, green: 16/255, blue: 3/255)
    static let good = Color(red: 121/255, green: 201/255, blue: 139/255)
    static let bad = Color(red: 240/255, green: 120/255, blue: 105/255)

    static let shine = LinearGradient(
        colors: [Color(red: 249/255, green: 227/255, blue: 163/255), gold, Color(red: 168/255, green: 119/255, blue: 42/255)],
        startPoint: .topLeading, endPoint: .bottomTrailing
    )

    @MainActor static func tap() { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
}

// MARK: - Buttons

struct GoldButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .foregroundStyle(Strix.ink)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 20)
            .frame(maxWidth: .infinity, minHeight: 58)
            .background(Strix.shine, in: RoundedRectangle(cornerRadius: 29, style: .continuous))
            .opacity(isEnabled ? 1 : 0.4)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.easeOut(duration: 0.15), value: configuration.isPressed)
    }
}

struct LineButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .foregroundStyle(Strix.light)
            .padding(.horizontal, 20)
            .frame(maxWidth: .infinity, minHeight: 54)
            .overlay(RoundedRectangle(cornerRadius: 27, style: .continuous).strokeBorder(Strix.bronze, lineWidth: 1.5))
            .contentShape(Rectangle())
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.easeOut(duration: 0.15), value: configuration.isPressed)
    }
}

/// For cards and icons: a small press, no other decoration.
struct PressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .contentShape(Rectangle())
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(.easeOut(duration: 0.15), value: configuration.isPressed)
    }
}

struct RoundIcon: View {
    let name: String
    var size: CGFloat = 44
    var filled = false

    var body: some View {
        Image(systemName: name)
            .font(.system(size: size * 0.42, weight: .medium))
            .foregroundStyle(filled ? Strix.ink : Strix.light)
            .frame(width: size, height: size)
            .background {
                if filled { Circle().fill(Strix.shine) } else { Circle().fill(Strix.panel) }
            }
            .overlay { if !filled { Circle().strokeBorder(Strix.line, lineWidth: 1) } }
    }
}

// MARK: - The owl

/// The owl's face. Each eye is an assistant: left Dot, right Duet.
struct OwlFace: View {
    let selected: AssistantKind
    /// 0 to 1: how much the chosen eye glows (listening, thinking, speaking).
    var glow: Double = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    // Eye centers in the picture, as a fraction of its side.
    static let leftEye = CGPoint(x: 0.3836, y: 0.3466)
    static let rightEye = CGPoint(x: 0.6192, y: 0.3466)
    static let eyeSize: CGFloat = 0.167

    var body: some View {
        GeometryReader { geo in
            let side = geo.size.width
            ZStack {
                Image("Owl").resizable().scaledToFit()
                eye(.chatgpt, at: Self.leftEye, side: side)
                eye(.claude, at: Self.rightEye, side: side)
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: selected)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.4), value: glow)
        .accessibilityHidden(true)
    }

    private func eye(_ who: AssistantKind, at point: CGPoint, side: CGFloat) -> some View {
        let d = side * Self.eyeSize
        let on = who == selected
        return ZStack {
            Circle().fill(RadialGradient(
                colors: [Color(red: 1, green: 214/255, blue: 120/255).opacity(on ? 0.2 + glow * 0.6 : 0), .clear],
                center: .center, startRadius: 0, endRadius: d * (0.42 + glow * 0.25)))
                .scaleEffect(1.4)
            Circle().fill(RadialGradient(
                stops: [.init(color: Strix.black, location: 0.34), .init(color: Strix.black.opacity(0), location: 0.72)],
                center: .center, startRadius: 0, endRadius: d * 0.5))
                .opacity(on ? 0 : 0.82)
        }
        .frame(width: d, height: d)
        .position(x: point.x * side, y: point.y * side)
    }
}

// MARK: - Small pieces

/// Dot and Duet, side by side.
struct AssistantPicker: View {
    let selected: AssistantKind
    @ObservedObject private var tokens = TokenMeter.shared
    let pick: (AssistantKind) -> Void

    init(selected: AssistantKind, pick: @escaping (AssistantKind) -> Void) {
        self.selected = selected
        self.pick = pick
    }

    var body: some View {
        HStack(spacing: 10) {
            chip(.chatgpt)
            chip(.claude)
        }
    }

    private func chip(_ who: AssistantKind) -> some View {
        let on = who == selected
        return Button { Strix.tap(); pick(who) } label: {
            VStack(spacing: 1) {
                Text(verbatim: who.nick)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(on ? Strix.light : Strix.text)
                Text(verbatim: who.displayName)
                    .font(.footnote)
                    .foregroundStyle(Strix.muted)
            }
            .frame(maxWidth: .infinity, minHeight: 62)
            .overlay(alignment: .bottom) { tokenBar(who) }
            .background(on ? Strix.amber : Strix.panel, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(on ? Strix.gold : Strix.line, lineWidth: on ? 2 : 1))
        }
        .buttonStyle(PressStyle())
        .accessibilityLabel(Text("\(who.nick), con \(who.displayName)"))
        .accessibilityValue(Text(verbatim: tokens.leftFraction(who).map { String(localized: "Quedan \(Int($0 * 100)) % de tus tokens") } ?? ""))
        .accessibilityAddTraits(on ? [.isSelected] : [])
    }

    /// What is left of the monthly limit, if there is one.
    @ViewBuilder
    private func tokenBar(_ who: AssistantKind) -> some View {
        if let left = tokens.leftFraction(who) {
            Capsule().fill(Strix.line).frame(width: 64, height: 3)
                .overlay(alignment: .leading) {
                    Capsule().fill(Strix.level(left)).frame(width: 64 * left, height: 3)
                }
                .padding(.bottom, 5)
        }
    }
}

/// Black background and gold title for every inner screen.
struct StrixScreen: ViewModifier {
    let title: LocalizedStringKey

    func body(content: Content) -> some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Strix.black.ignoresSafeArea())
            .foregroundStyle(Strix.text)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(Strix.black, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbar(.visible, for: .navigationBar)
    }
}

extension View {
    func strixScreen(_ title: LocalizedStringKey) -> some View { modifier(StrixScreen(title: title)) }

    func strixCard(_ radius: CGFloat = 24) -> some View {
        background(Strix.panel, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(Strix.line, lineWidth: 1))
    }
}
