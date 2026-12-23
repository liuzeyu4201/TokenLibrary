import SwiftUI

/// Keep motion local to the view that owns it. Search, polling and editor updates
/// must never inherit a spring from the shelf.
enum LibraryMotion {
    static let turn = Animation.spring(duration: 0.48, bounce: 0.12)
    static let glide = Animation.timingCurve(0.18, 0.82, 0.24, 1, duration: 0.36)
    static let touch = Animation.spring(duration: 0.22, bounce: 0.15)
    static let fade = Animation.easeOut(duration: 0.14)

    static func reveal(_ index: Int) -> Animation {
        .timingCurve(0.16, 0.86, 0.22, 1, duration: 0.48)
            .delay(Double(min(max(index, 0), 6)) * 0.038)
    }

    static func typeset(reduced: Bool) -> AnyTransition {
        guard !reduced else { return .opacity }
        return .asymmetric(insertion: .offset(y: 16).combined(with: .opacity),
                           removal: .offset(y: -12).combined(with: .opacity))
    }
}

private struct PrintEntrance: ViewModifier {
    let index: Int
    let hinge: Bool
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var appeared = false

    func body(content: Content) -> some View {
        let ready = reduced || appeared
        content
            .rotation3DEffect(.degrees(hinge && !ready ? -36 : 0), axis: (0, 1, 0), anchor: .leading, perspective: 0.38)
            .offset(y: ready ? 0 : (hinge ? 28 : 16))
            .opacity(ready ? 1 : 0)
            .animation(reduced ? nil : LibraryMotion.reveal(index), value: appeared)
            .onAppear { appeared = true }
    }
}

extension View {
    /// Only choreograph the first few entries. Offscreen lazy cells must be
    /// ready to read immediately, even at high scroll velocities.
    @ViewBuilder
    func printEntrance(_ index: Int? = 0, hinge: Bool = false) -> some View {
        if let index {
            modifier(PrintEntrance(index: index, hinge: hinge))
        } else {
            self
        }
    }

    func shelfScroll() -> some View {
        modifier(ShelfScroll())
    }

    func inkPress(_ pressed: Bool) -> some View {
        modifier(InkPress(pressed: pressed))
    }

    func shelfHighlight(radius: CGFloat = 10) -> some View {
        modifier(ShelfHighlight(radius: radius))
    }

    func inkNumber(_ value: Int) -> some View {
        modifier(InkCounter(value: value))
    }
}

/// Only the leading and trailing edges of the viewport move. SwiftUI runs
/// the transforms directly from the scroll phase, without per-frame state writes.
private struct ShelfScroll: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduced

    func body(content: Content) -> some View {
        content.scrollTransition(reduced ? .identity : .interactive, axis: .vertical) { view, phase in
            view
                .opacity(phase.isIdentity ? 1 : 0.74)
                .scaleEffect(phase.isIdentity ? 1 : 0.95)
                .rotation3DEffect(.degrees(phase.value * -9), axis: (1, 0, 0), perspective: 0.36)
        }
    }
}

private struct InkCounter: ViewModifier {
    let value: Int
    @Environment(\.accessibilityReduceMotion) private var reduced

    func body(content: Content) -> some View {
        content.monospacedDigit()
            .contentTransition(reduced ? .identity : .numericText(value: Double(value)))
            .animation(reduced ? nil : LibraryMotion.glide, value: value)
    }
}

private struct InkPress: ViewModifier {
    let pressed: Bool
    @Environment(\.accessibilityReduceMotion) private var reduced

    func body(content: Content) -> some View {
        content
            .scaleEffect(pressed && !reduced ? 0.96 : 1)
            .opacity(pressed ? 0.78 : 1)
            .animation(reduced ? nil : LibraryMotion.touch, value: pressed)
    }
}

struct ShelfButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.inkPress(configuration.isPressed)
    }
}

private struct ShelfHighlight: ViewModifier {
    let radius: CGFloat
    @State private var hovered = false
    @Environment(\.accessibilityReduceMotion) private var reduced

    func body(content: Content) -> some View {
        content
            .overlay {
                RoundedRectangle(cornerRadius: radius)
                    .fill(LibraryPalette.pine.opacity(hovered ? 0.065 : 0))
                    .allowsHitTesting(false)
            }
            .offset(y: hovered && !reduced ? -2 : 0)
            .animation(reduced ? nil : LibraryMotion.touch, value: hovered)
            .onHover { hovered = $0 }
    }
}

/// The binding stays pinned. A narrow reflection travels across the moving
/// cover, then leaves the title unobstructed. No timers or pointer polling.
struct JacketButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Lift(label: configuration.label, pressed: configuration.isPressed)
    }

    private struct Lift: View {
        let label: ButtonStyleConfiguration.Label
        let pressed: Bool
        @Environment(\.accessibilityReduceMotion) private var reduced
        @State private var hovered = false

        var body: some View {
            let raised = hovered && !pressed && !reduced
            label
                .overlay {
                    if !reduced {
                        GeometryReader { proxy in
                            LinearGradient(colors: [.clear, .white.opacity(0.25), .clear],
                                           startPoint: .leading, endPoint: .trailing)
                                .frame(width: proxy.size.width * 0.65)
                                .rotationEffect(.degrees(18))
                                .scaleEffect(y: 1.5)
                                .offset(x: proxy.size.width * (hovered ? 1.36 : -1.05))
                                .opacity(hovered ? 1 : 0)
                                .animation(hovered ? .easeOut(duration: 0.56) : nil, value: hovered)
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                        .allowsHitTesting(false)
                    }
                }
                .shadow(color: .black.opacity(raised ? 0.18 : 0), radius: raised ? 10 : 0, y: raised ? 9 : 0)
                .rotation3DEffect(.degrees(raised ? -13 : 0), axis: (0, 1, 0), anchor: .leading, perspective: 0.48)
                .offset(y: raised ? -7 : 0)
                .animation(reduced ? nil : LibraryMotion.turn, value: raised)
                .inkPress(pressed)
                .onHover { hovered = $0 }
        }
    }
}

struct ReadingProgress: View {
    let fraction: Double
    var color: Color = LibraryPalette.pine
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var appeared = false

    var body: some View {
        Capsule().fill(color)
            .scaleEffect(x: appeared || reduced ? min(1, max(0, fraction)) : 0, anchor: .leading)
            .animation(reduced ? nil : LibraryMotion.glide, value: fraction)
            .animation(reduced ? nil : LibraryMotion.reveal(3), value: appeared)
            .onAppear { appeared = true }
            .accessibilityHidden(true)
    }
}
