import SwiftUI

// MARK: - الألوان

enum Ink {
    static let deep = Color(red: 0.02, green: 0.10, blue: 0.16)
    static let sea = Color(red: 0.03, green: 0.30, blue: 0.38)
    static let foam = Color(red: 0.38, green: 0.86, blue: 0.82)
    static let sun = Color(red: 1.00, green: 0.66, blue: 0.42)
    static let coral = Color(red: 0.95, green: 0.38, blue: 0.36)
}

// MARK: - الزجاج
// macOS 26 وفوق: Liquid Glass الأصلي. أقدم من كذا: زجاج ضبابي قريب منه.

extension View {
    @ViewBuilder
    func liquid<S: Shape>(_ shape: S, tint: Color? = nil, interactive: Bool = false) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, iOS 26.0, *) {
            // الزجاج الصافي: يخلي البحر والألوان تبان من وراه
            self.glassEffect(Glass.clear.tint(tint ?? .white.opacity(0.08)).interactive(interactive), in: shape)
        } else {
            self.oldGlass(shape, tint: tint)
        }
        #else
        self.oldGlass(shape, tint: tint)
        #endif
    }

    func oldGlass<S: Shape>(_ shape: S, tint: Color?) -> some View {
        self
            .background(shape.fill(tint ?? .clear))
            .background(.ultraThinMaterial, in: shape)
            .overlay(
                shape.stroke(
                    LinearGradient(colors: [.white.opacity(0.55), .white.opacity(0.08), .white.opacity(0.25)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.25), radius: 18, y: 8)
    }
}

/// يجمع قطع الزجاج عشان تذوب في بعضها لما تتقارب.
struct GlassGroup<Content: View>: View {
    var spacing: CGFloat = 14
    @ViewBuilder var content: () -> Content

    var body: some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, iOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) { content() }
        } else {
            content()
        }
        #else
        content()
        #endif
    }
}

struct PressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.75 : 1)
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.6), value: configuration.isPressed)
    }
}

struct GlassIconButton: View {
    let icon: String
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .semibold))
                .frame(width: 34, height: 34)
                .liquid(Circle(), interactive: true)
        }
        .buttonStyle(PressStyle())
        .accessibilityLabel(help)
        #if os(macOS)
        .help(help)
        #endif
    }
}

// MARK: - الخلفية المتحركة

struct SeaBackground: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if os(macOS)
    @Environment(\.controlActiveState) private var active
    private var asleep: Bool { active == .inactive }
    #else
    @Environment(\.scenePhase) private var phase
    private var asleep: Bool { phase != .active }
    #endif

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24, paused: reduceMotion || asleep)) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            GeometryReader { g in
                ZStack {
                    LinearGradient(colors: [Ink.sea, Ink.deep], startPoint: .top, endPoint: .bottom)
                    blob(Ink.foam.opacity(0.55), g.size, 0.62, x: 0.18 + 0.10 * sin(t * 0.17), y: 0.22 + 0.10 * cos(t * 0.13))
                    blob(Ink.sun.opacity(0.62), g.size, 0.48, x: 0.86 + 0.08 * cos(t * 0.15), y: 0.12 + 0.08 * sin(t * 0.19))
                    blob(Ink.coral.opacity(0.38), g.size, 0.50, x: 0.72 + 0.12 * sin(t * 0.11), y: 0.90 + 0.06 * cos(t * 0.17))
                    blob(Ink.sea, g.size, 0.70, x: 0.25 + 0.10 * cos(t * 0.12), y: 0.88 + 0.08 * sin(t * 0.14))
                }
            }
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }

    private func blob(_ c: Color, _ size: CGSize, _ scale: CGFloat, x: Double, y: Double) -> some View {
        let r = max(size.width, size.height) * scale
        return Circle()
            .fill(RadialGradient(colors: [c, c.opacity(0)], center: .center, startRadius: 0, endRadius: r / 2))
            .frame(width: r, height: r)
            .position(x: size.width * x, y: size.height * y)
    }
}

// MARK: - الموج: التحميل يعبّي البطاقة موية

struct Wave: Shape {
    var level: Double       // 0...1 نسبة الامتلاء
    var phase: Double
    var height: CGFloat = 5

    // نثبّت الاتجاه هنا، والقلب للعربي يصير في WaterFill
    var layoutDirectionBehavior: LayoutDirectionBehavior { .fixed }

    var animatableData: Double {
        get { level }
        set { level = newValue }
    }

    func path(in r: CGRect) -> Path {
        var p = Path()
        // الامتلاء أفقي من جهة البداية، وحافته تتموّج
        let edge = r.width * level
        let amp = level > 0.001 && level < 0.999 ? height : 0
        p.move(to: CGPoint(x: 0, y: 0))
        var y: CGFloat = 0
        while y <= r.height {
            let x = edge + amp * sin(Double(y) / 17 + phase) + amp * 0.5 * sin(Double(y) / 9 - phase * 1.4)
            p.addLine(to: CGPoint(x: min(max(x, 0), r.width), y: y))
            y += 2
        }
        p.addLine(to: CGPoint(x: 0, y: r.height))
        p.closeSubpath()
        return p
    }
}

struct WaterFill: View {
    let level: Double
    let moving: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion || !moving)) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 6283)
            ZStack {
                Wave(level: min(level + 0.012, 1), phase: t * 1.3 + 1.5, height: 7).fill(Ink.foam.opacity(0.22))
                Wave(level: level, phase: t * 2)
                    .fill(LinearGradient(colors: [Ink.foam.opacity(0.30), Ink.foam.opacity(0.52)], startPoint: .leading, endPoint: .trailing))
            }
        }
        // المسار مرسوم من اليسار، فنقلبه عشان يمشي مع العربي
        .scaleEffect(x: -1, y: 1)
        .animation(.easeOut(duration: 0.5), value: level)
        .accessibilityHidden(true)
    }
}
