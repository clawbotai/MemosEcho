import SwiftUI

private extension Color {
    init(hex: Int) {
        self.init(.sRGB, red: Double(hex >> 16) / 255, green: Double((hex >> 8) & 255) / 255,
                  blue: Double(hex & 255) / 255)
    }
}

enum MemosTheme {
    static let jade = Color(hex: 0x2BC672), light = Color(hex: 0x34D67E), deep = Color(hex: 0x1EB363)
    static let mint = Color(hex: 0xE9F9F0), glow = Color(hex: 0xA6F0C6)
    static let coral = Color(hex: 0xF25C4D), amber = Color(hex: 0xFFC16C)
    static let leaf = Color(hex: 0x137849), rose = Color(hex: 0xFFF1EE), rust = Color(hex: 0xB53F34)
    static let paper = Color(hex: 0xF5F7F6), white = Color.white, edge = Color(hex: 0xE7EFEA)
    static let ink = Color(hex: 0x1A2420), sub = Color(hex: 0x6B7B74), muted = Color(hex: 0x94A49C)
    static let mist = Color(hex: 0xE0EFE6), disabled = Color(hex: 0x7B9E89)
    static let black = Color.black, coal = Color(hex: 0x131B17), rim = Color.white.opacity(0.08)
    static let fog = Color(hex: 0xB4C1BB), pause = Color(hex: 0x252A28)
    static let off = Color(hex: 0xDFE6E2), shadow = Color(hex: 0x163C2A)
    static let gradient = LinearGradient(colors: [light, deep], startPoint: .init(x: 0.21, y: -0.1),
                                         endPoint: .init(x: 0.79, y: 1.1))
    static let overview = LinearGradient(colors: [.white.opacity(0.2), mint.opacity(0.9)],
                                        startPoint: .init(x: -0.09, y: 0.16), endPoint: .init(x: 1.09, y: 0.84))
    static func time(_ duration: TimeInterval) -> String {
        let seconds = Int(duration)
        let short = String(format: "%02d:%02d", seconds / 60 % 60, seconds % 60)
        return seconds >= 3600 ? String(format: "%02d:", seconds / 3600) + short : short
    }
}

private struct MemosFont: ViewModifier {
    @ScaledMetric var size: CGFloat
    let weight: Font.Weight
    let rounded: Bool

    func body(content: Content) -> some View {
        content.font(.system(size: size, weight: weight, design: rounded ? .rounded : .default))
    }
}

extension View {
    func memosFont(_ size: CGFloat, _ weight: Font.Weight = .regular, rounded: Bool = false) -> some View {
        modifier(MemosFont(size: size, weight: weight, rounded: rounded))
    }

    func pill(_ background: Color, _ foreground: Color, height: CGFloat, inset: CGFloat = 10) -> some View {
        foregroundStyle(foreground).padding(.horizontal, inset).frame(minHeight: height)
            .background(background, in: Capsule())
    }
}

struct RecordLight: View {
    let paused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dim = false
    var body: some View {
        Circle().fill(paused ? MemosTheme.amber : MemosTheme.coral).frame(width: 8, height: 8)
            .opacity(dim && !paused && !reduceMotion ? 0.45 : 1)
            .onChange(of: paused || reduceMotion, initial: true) { _, frozen in
                withAnimation(frozen ? nil : .easeInOut(duration: 0.75).repeatForever()) { dim = !frozen }
            }.accessibilityHidden(true)
    }
}

struct SendStyle: ButtonStyle {
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.isEnabled) private var enabled
    var height: CGFloat = 42
    var radius: CGFloat = 30
    var width: CGFloat = 95
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.memosFont(15, .semibold)
            .foregroundStyle(enabled ? .white : MemosTheme.disabled)
            .frame(minWidth: width, minHeight: height)
            .background(enabled ? (contrast == .increased ? MemosTheme.leaf : MemosTheme.jade) : MemosTheme.mist,
                        in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .opacity(configuration.isPressed ? 0.72 : 1)
    }
}

#if os(iOS)
enum IOSTheme {
    static let page = Color(hex: 0xF5F5F5), border = Color(hex: 0xECECEC)
    static let divider = Color(hex: 0xEFEFEF), edge = Color(hex: 0xE8E8E8)
    static let ink = Color(hex: 0x222222), navigation = Color(hex: 0x444444)
    static let action = Color(hex: 0x666666), retry = Color(hex: 0x555555)
    static let status = Color(hex: 0x777777), secondary = Color(hex: 0x999999)
    static let placeholder = Color(hex: 0xBBBBBB), disabled = Color(hex: 0xF2F2F2)
    static let tag = Color(hex: 0xF2F3F5), tagText = Color(hex: 0x5A626A)
    static let addBorder = Color(hex: 0xE3E3E3), track = Color(hex: 0xDEDEDE)
    static let audio = Color(hex: 0xF7F7F7), dot = Color(hex: 0x888888), wave = Color(hex: 0xAAAAAA)
    static let audioDivider = Color(hex: 0xEAEAEA)
    static let missingAudio = Color(hex: 0xE6E6E6), missingWave = Color(hex: 0x8F8F8F)
    static let green = Color(hex: 0x30CF79), pressed = Color(hex: 0x26B868), error = Color(hex: 0xB36767)
}

extension View {
    func memoCard(vertical: CGFloat = 16) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12)
        return frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16).padding(.vertical, vertical)
            .background(.white, in: shape).overlay(shape.strokeBorder(IOSTheme.border, lineWidth: 0.5))
    }

    func tagStyle() -> some View {
        font(.system(size: 12)).lineLimit(1).foregroundStyle(IOSTheme.tagText)
            .padding(.horizontal, 8).frame(height: 22)
            .background(IOSTheme.tag, in: RoundedRectangle(cornerRadius: 6))
    }
}

struct PrimaryStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    var width: CGFloat?
    let height: CGFloat

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 15, weight: .medium)).lineLimit(1)
            .foregroundStyle(enabled ? .white : IOSTheme.placeholder)
            .frame(width: width, height: height)
            .background(enabled ? (configuration.isPressed ? IOSTheme.pressed : IOSTheme.green) : IOSTheme.disabled,
                        in: RoundedRectangle(cornerRadius: 8))
    }
}

struct HeaderAction: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 13))
            .foregroundStyle(enabled ? IOSTheme.action : IOSTheme.placeholder)
            .frame(height: 44).contentShape(Rectangle())
    }
}

struct PageHeader: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    var body: some View {
        Text(title).font(.system(size: 17, weight: .semibold)).frame(maxWidth: .infinity, minHeight: 50)
            .overlay(alignment: .leading) {
                Button { dismiss() } label: {
                    Image(systemName: "chevron.left").font(.system(size: 18, weight: .medium))
                        .foregroundStyle(IOSTheme.navigation).frame(width: 44, height: 44).contentShape(Rectangle())
                }.accessibilityLabel("返回").padding(.leading, 4)
            }
    }
}

struct TagFlow: Layout {
    var trailing = false

    private func layout(width: CGFloat, subviews: Subviews) -> (size: CGSize, frames: [CGRect]) {
        var frames = [CGRect]()
        var x: CGFloat = 0, y: CGFloat = 0
        for view in subviews {
            let length = min(width, view.sizeThatFits(.unspecified).width)
            if x > 0 && x + length > width {
                x = 0
                y += 28
            }
            frames.append(CGRect(x: x, y: y, width: length, height: 22))
            x += length + 6
        }
        if trailing && width.isFinite {
            var offset: CGFloat = 0
            for index in frames.indices.reversed() {
                if index == frames.count - 1 || frames[index + 1].minY != frames[index].minY {
                    offset = width - frames[index].maxX
                }
                frames[index].origin.x += offset
            }
        }
        let size = CGSize(width: width.isFinite ? width : max(0, x - 6), height: frames.last?.maxY ?? 0)
        return (size, frames)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        layout(width: proposal.width ?? .infinity, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, frame) in zip(subviews, layout(width: bounds.width, subviews: subviews).frames) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                       proposal: ProposedViewSize(frame.size))
        }
    }
}

struct TagStrip: View {
    let tags: [String]
    var body: some View {
        TagFlow {
            ForEach(tags, id: \.self) { tag in Text("#" + tag).tagStyle() }
        }
    }
}
#endif
