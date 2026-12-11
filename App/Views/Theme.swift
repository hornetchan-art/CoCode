import SwiftUI

/// VISION-Ping's look, shared with Vpin: deep blue page, off-white ink.
enum Theme {
    static let page = Color(hex: 0x1B3B8F)
    static let deep = Color(hex: 0x14307A)
    static let ink = Color(hex: 0xF4F7FF)
    static let haze = ink.opacity(0.62)
    static let faint = ink.opacity(0.22)
    static let wash = ink.opacity(0.08)
    static let yellow = Color(hex: 0xFFE27A)
    static let orange = Color(hex: 0xFFA94D)
    static let pink = Color(hex: 0xFF7A9A)

    static func display(_ size: CGFloat, _ weight: Font.Weight = .semibold) -> Font {
        .system(size: size, weight: weight)
    }

    static func text(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight)
    }

    static func mono(_ size: CGFloat) -> Font {
        .system(size: size, design: .monospaced)
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255,
                  opacity: 1)
    }
}

/// VISION-Ping's outlined pill button; `filled` fills it with ink.
/// On iOS 26 it is a Liquid Glass capsule instead (ink-tinted when `filled`).
struct PillButtonStyle: ButtonStyle {
    var filled = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let label = configuration.label
            .font(Theme.text(13, .medium))
            .foregroundStyle(filled ? Theme.page : Theme.ink)
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .contentShape(Capsule())
        if #available(iOS 26, *) {
            label
                .glassEffect(.regular.tint(filled ? Theme.ink : nil).interactive(isEnabled), in: Capsule())
                .opacity(isEnabled ? 1 : 0.5)
        } else {
            label
                .background(Capsule().fill(filled ? Theme.ink : Color.clear))
                .overlay(Capsule().strokeBorder(filled ? Theme.ink : (configuration.isPressed ? Theme.ink : Theme.faint), lineWidth: 1))
                .opacity(configuration.isPressed ? 0.8 : 1)
        }
    }
}

struct StatusDot: View {
    var color: Color = Theme.yellow
    var busy = false
    @State private var dim = false

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 8, height: 8)
            .opacity(busy && dim ? 0.25 : 1)
            .onAppear { animate() }
            .onChange(of: busy) { _, _ in animate() }
    }

    private func animate() {
        if busy {
            withAnimation(.easeInOut(duration: 0.6).repeatForever(autoreverses: true)) { dim = true }
        } else {
            withAnimation(.default) { dim = false }
        }
    }
}

/// A rounded panel on the page.
struct Card<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) { content }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassSurface(RoundedRectangle(cornerRadius: 14, style: .continuous)) {
                RoundedRectangle(cornerRadius: 10).fill(Theme.wash)
            }
    }
}

/// Text field styled for the dark page.
struct FieldStyle: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(Theme.text(15))
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .glassSurface(RoundedRectangle(cornerRadius: 10, style: .continuous), tint: Theme.deep.opacity(0.3)) {
                RoundedRectangle(cornerRadius: 8).fill(Theme.wash)
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.faint, lineWidth: 1))
            }
    }
}

/// The bottom input area of the chat and task screens. It sits inside the
/// tab dock's rounded box, so it draws no box of its own.
struct ComposerBox: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension View {
    /// Liquid Glass in `shape` on iOS 26 and later; before that, `fallback` drawn behind the view.
    @ViewBuilder
    func glassSurface<S: Shape, F: View>(_ shape: S, tint: Color? = nil, interactive: Bool = false,
                                         @ViewBuilder fallback: () -> F) -> some View
    {
        if #available(iOS 26, *) {
            glassEffect(.regular.tint(tint).interactive(interactive), in: shape)
        } else {
            background { fallback() }
        }
    }

    func fieldStyle() -> some View { modifier(FieldStyle()) }

    func composerBox() -> some View { modifier(ComposerBox()) }

    /// A text field inside the composer box, which already draws the border.
    func composerField() -> some View {
        font(Theme.text(15)).padding(.horizontal, 4).padding(.vertical, 9)
    }

    /// Full-width page with the page color behind it, like every Vpin screen.
    func pageStyle() -> some View {
        frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Theme.page.ignoresSafeArea())
    }
}
