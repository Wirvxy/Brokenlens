import SwiftUI

extension View {
    /// iOS 26 Liquid Glass when the app is built with the iOS 26 SDK and runs on iOS 26 or later;
    /// frosted glass on older systems.
    @ViewBuilder
    func glassBackground<S: Shape>(_ shape: S, tint: Color? = nil, interactive: Bool = false) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            self.glassEffect(makeLiquidGlass(tint: tint, interactive: interactive), in: shape)
        } else {
            self.background(FrostedGlass(shape: shape, tint: tint))
        }
        #else
        self.background(FrostedGlass(shape: shape, tint: tint))
        #endif
    }
}

#if compiler(>=6.2)
@available(iOS 26.0, *)
private func makeLiquidGlass(tint: Color?, interactive: Bool) -> Glass {
    var glass = Glass.regular
    if let tint { glass = glass.tint(tint) }
    if interactive { glass = glass.interactive() }
    return glass
}
#endif

private struct FrostedGlass<S: Shape>: View {
    let shape: S
    let tint: Color?

    var body: some View {
        ZStack {
            shape.fill(.ultraThinMaterial)
            if let tint { shape.fill(tint.opacity(0.55)) }
            shape.stroke(Color.white.opacity(0.18), lineWidth: 0.5)
        }
    }
}

/// A round glass button face with an SF Symbol.
struct GlassIcon: View {
    let systemName: String
    var size: CGFloat = 40
    var tint: Color? = nil
    var foreground: Color = .white

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: size * 0.42, weight: .semibold))
            .foregroundColor(foreground)
            .frame(width: size, height: size)
            .glassBackground(Circle(), tint: tint, interactive: true)
    }
}
