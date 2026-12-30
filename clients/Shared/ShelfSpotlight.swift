import SwiftUI
import LibraryCore

enum ShelfScene: String, CaseIterable {
    static let preference = "library.shelfScene"
    case snow, still, blue

    var label: String {
        switch self {
        case .snow: "圣诞飘雪"
        case .still: "静谧雪夜"
        case .blue: "经典蓝"
        }
    }

    var symbol: String {
        switch self {
        case .snow: "snowflake"
        case .still: "moon.stars"
        case .blue: "books.vertical"
        }
    }

}

struct ShelfScenePicker: View {
    @AppStorage(ShelfScene.preference) private var scene = ShelfScene.snow
    var body: some View {
        Picker("书架主题", selection: $scene) {
            ForEach(ShelfScene.allCases, id: \.self) { option in
                Label(option.label, systemImage: option.symbol).tag(option)
            }
        }
    }
}

/// Only the transparent foreground updates on a timer. The illustration,
/// text and library index stay out of the animation loop.
private struct Snowfall: View {
    let active: Bool
    let artWidth: CGFloat
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var visible = true

    private struct Flake {
        let x: CGFloat
        let y: CGFloat
        let depth: CGFloat
        let drift: CGFloat
    }

    private static let flakes: [Flake] = (0..<112).map { index in
        func noise(_ salt: Double) -> CGFloat {
            let v = sin(Double(index + 1) * salt) * 43758.5453
            return CGFloat(v - floor(v))
        }
        return Flake(x: noise(78.23), y: noise(31.75), depth: noise(93.53), drift: noise(15.86))
    }

    var body: some View {
        let playing = active && visible && phase == .active && !reduced
        TimelineView(.animation(minimumInterval: 1.0 / 24, paused: !playing)) { tick in
            Canvas { context, size in
                let time = tick.date.timeIntervalSinceReferenceDate
                // The 3:1 artwork is scaled to fill and pinned to the right.
                // Keep the glint on the tree's star when the window resizes.
                let span = max(artWidth, size.height * 3)
                let center = CGPoint(x: size.width - span * 0.071, y: size.height / 2 - span * 0.12)
                let flare = 0.5 + 0.5 * cos(time * 1.9)
                let glow = CGRect(x: center.x - 25, y: center.y - 25, width: 50, height: 50)
                context.fill(Path(ellipseIn: glow), with: .radialGradient(
                    Gradient(colors: [.white.opacity(0.8 * flare), .yellow.opacity(0.24 * flare), .clear]),
                    center: center, startRadius: 0, endRadius: 25))
                let count = min(Self.flakes.count, Int(size.width / 8.5) + 12)
                for flake in Self.flakes.prefix(count) {
                    let x = size.width * (0.31 + 0.69 * flake.x) + 11 * sin(time * 0.62 + flake.drift * 18)
                    let cycle = time / (19 - 13 * flake.depth) + flake.y
                    let y = (cycle - floor(cycle)) * (size.height + 12) - 6
                    let radius = 0.52 + 1.52 * flake.depth * flake.depth
                    let alpha = (0.24 + 0.64 * flake.depth) * min(1, flake.x * 5)
                    let dot = CGRect(x: x, y: y, width: radius * 2, height: radius * 2)
                    context.fill(Path(ellipseIn: dot), with: .color(.white.opacity(alpha)))
                }
            }
        }
        .onGeometryChange(for: Bool.self) { $0.frame(in: .scrollView).maxY > 0 } action: { visible = $0 }
        .allowsHitTesting(false).accessibilityHidden(true)
    }
}

struct ShelfSpotlight: View {
    let item: ShelfItem?
    let continuing: Bool
    let width: CGFloat
    let active: Bool
    @AppStorage(ShelfScene.preference) private var scene = ShelfScene.snow
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.dynamicTypeSize) private var type
    @State private var hovered = false

    private var compact: Bool { width < 570 }
    private var inset: CGFloat { compact ? max(16, width * 0.055) : min(52, width * 0.05) }
    private var height: CGFloat { compact ? 203 : min(338, max(244, width * 0.3)) }
    private var lift: Bool { hovered && !reduced }
    private var action: String { item == nil ? "添加图书" : continuing ? "接着读" : "开始阅读" }
    private var caption: String { item == nil ? "家庭图书馆" : continuing ? "继续阅读" : "最近入藏" }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 9 : 13) {
            HStack(spacing: 8) {
                Image(systemName: scene == .blue ? "book.fill" : "snowflake")
                Text(caption).tracking(2)
                Capsule().fill(.white.opacity(0.54)).frame(width: 26, height: 1)
            }
            .font(.system(size: compact ? 11 : 13, weight: .semibold))
            .foregroundStyle(Color(red: 0.78, green: 0.88, blue: 1))
            Text(item?.title ?? (scene == .blue ? "我的书架" : "圣诞书房"))
                .font(.custom("Songti SC Bold", size: compact ? 25 : min(42, width * 0.048)))
                .lineLimit(2).minimumScaleFactor(0.7)
                .fixedSize(horizontal: false, vertical: true)
                .shadow(color: .black.opacity(0.23), radius: 3, y: 1)
            if let item {
                HStack(spacing: 6) {
                    Text(item.byline).lineLimit(1)
                    if continuing, let position = item.position {
                        Text("·")
                        Text(position.summary).monospacedDigit().lineLimit(1).layoutPriority(1)
                    }
                }
                .font(.system(size: compact ? 12 : 15)).foregroundStyle(.white.opacity(0.92))
                .minimumScaleFactor(0.8)
                if continuing, let fraction = item.fraction {
                    HStack(spacing: 9) {
                        ReadingProgress(fraction: fraction, color: .white)
                            .frame(maxWidth: compact ? 110 : 180).frame(height: 3)
                            .background(.white.opacity(0.24), in: Capsule())
                        Text(fraction, format: .percent.precision(.fractionLength(0)))
                            .font(.system(size: 12, weight: .semibold)).monospacedDigit()
                    }
                }
            } else {
                Text("从第一本书开始").font(.callout).foregroundStyle(.white.opacity(0.9))
            }
            HStack(spacing: compact ? 11 : 16) {
                Text(action).font(.system(size: compact ? 13 : 15, weight: .semibold))
                Image(systemName: item == nil ? "plus" : "arrow.right")
                    .offset(x: lift ? 3 : 0)
            }
            .foregroundStyle(Color(red: 0.06, green: 0.15, blue: 0.38))
            .padding(.horizontal, compact ? 16 : 22).frame(height: compact ? 38 : 43)
            .background(.white, in: Capsule())
            .shadow(color: .black.opacity(0.15), radius: 8, y: 4)
            .padding(.top, compact ? 3 : 6)
        }
        .multilineTextAlignment(.leading)
        .foregroundStyle(.white)
        .frame(width: max(132, width * (type.isAccessibilitySize ? 0.81 : compact ? 0.53 : 0.43)), alignment: .leading)
        .padding(.leading, inset).padding(.vertical, compact ? 17 : 23)
        .frame(maxWidth: .infinity, minHeight: height, alignment: .leading)
        .background { artwork }
        .clipShape(RoundedRectangle(cornerRadius: compact ? 18 : 24, style: .continuous))
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .animation(reduced ? nil : LibraryMotion.turn, value: lift)
        .animation(reduced ? nil : LibraryMotion.glide, value: scene)
        .accessibilityElement(children: .combine)
    }

    private var artwork: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let ink = Color(red: 0.015, green: 0.055, blue: 0.245)
            ZStack(alignment: .trailing) {
                if scene == .blue {
                    LinearGradient(colors: [ink, LibraryPalette.evergreen, .cyan],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                    if let item {
                        Jacket(item: item)
                            .frame(width: min(size.height * 0.48, size.width * 0.24))
                            .rotationEffect(.degrees(lift ? 3 : 8))
                            .padding(.trailing, size.width * 0.11)
                    }
                } else {
                    let artWidth = min(size.width, size.height * 3.36)
                    ink
                    Image("SnowLibrary")
                        .resizable().scaledToFill()
                        .frame(width: artWidth, height: size.height, alignment: .trailing)
                        .scaleEffect(lift ? 1.028 : 1, anchor: UnitPoint(x: 0.93, y: 0.14))
                        .clipped()
                        .mask(LinearGradient(colors: [.clear, .black],
                                             startPoint: .leading, endPoint: UnitPoint(x: 0.16, y: 0)))
                    LinearGradient(stops: [
                        .init(color: ink.opacity(compact ? 0.95 : 0.25), location: 0),
                        .init(color: ink.opacity(compact ? 0.65 : 0.24), location: compact ? 0.4 : 0.35),
                        .init(color: .clear, location: type.isAccessibilitySize ? 1 : compact ? 0.75 : 0.57)
                    ], startPoint: .leading, endPoint: .trailing)
                    if scene == .snow && !reduced {
                        Snowfall(active: active, artWidth: artWidth)
                    }
                }
            }
            .frame(width: size.width, height: size.height, alignment: .trailing)
            .allowsHitTesting(false).accessibilityHidden(true)
        }
    }
}

struct ReadingRail: View {
    let index: ShelfIndex
    let current: ShelfFilter?
    let choose: (ShelfFilter) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Namespace private var selection

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("我的阅读").font(.system(size: 12, weight: .medium)).tracking(1.5)
                .foregroundStyle(LibraryPalette.muted).padding(.leading, 14).padding(.bottom, 9)
            link(.reading, "book", index.reading.count)
            link(.wanted, "bookmark", index.wanted.count)
            link(.finished, "checkmark.circle", index.finished.count)
            link(.downloaded, "arrow.down.to.line", index.downloaded.count)
        }
        .animation(reduced ? nil : LibraryMotion.glide, value: current)
    }

    private func link(_ filter: ShelfFilter, _ icon: String, _ count: Int) -> some View {
        let chosen = current == filter
        return Button { choose(chosen ? .all : filter) } label: {
            HStack(spacing: 10) {
                Image(systemName: icon).frame(width: 20)
                Text(filter.title(in: index)).lineLimit(1)
                Spacer(minLength: 4)
                Text("\(count)").inkNumber(count).font(.callout)
                    .foregroundStyle(chosen ? LibraryPalette.pine : LibraryPalette.muted)
            }
            .foregroundStyle(chosen ? LibraryPalette.pine : LibraryPalette.ink)
            .font(.system(size: 14, weight: chosen ? .semibold : .regular))
            .padding(.horizontal, 13).frame(height: 40)
            .background {
                if chosen {
                    RoundedRectangle(cornerRadius: 10).fill(LibraryPalette.selected)
                        .matchedGeometryEffect(id: "reading", in: selection)
                }
            }
            .contentShape(Rectangle()).shelfHighlight()
        }
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }
}

enum ShelfSort: String, CaseIterable, Sendable {
    static let preference = "library.shelfSort"
    static let ascendingPreference = "library.shelfSortAscending"
    case createdAt, lastReadAt

    var label: String {
        switch self {
        case .createdAt: "创建时间"
        case .lastReadAt: "最后阅读时间"
        }
    }

    var compactLabel: String {
        switch self {
        case .createdAt: "创建时间"
        case .lastReadAt: "最后阅读"
        }
    }

    func orderLabel(ascending: Bool) -> String {
        switch (self, ascending) {
        case (.createdAt, false): "最新创建在前"
        case (.createdAt, true): "最早创建在前"
        case (.lastReadAt, false): "最近阅读在前"
        case (.lastReadAt, true): "最早阅读在前"
        }
    }
}

/// Editorial sort switcher paired visually with `ShelfLayoutPicker`.
/// Wide screens expose both options for one-click switching (tapping the active
/// pill flips direction); compact and accessibility layouts fold into a matching pill menu.
struct ShelfSortPicker: View {
    @Binding var sort: ShelfSort
    @Binding var ascending: Bool
    let compact: Bool
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.dynamicTypeSize) private var typeSize
    @Namespace private var selection
    @State private var hovered: ShelfSort?

    private var collapsed: Bool { compact || typeSize.isAccessibilitySize }

    var body: some View {
        if collapsed {
            compactMenu
        } else {
            inlineSegmented
        }
    }

    private func select(_ option: ShelfSort) {
        if sort == option {
            ascending.toggle()
        } else {
            sort = option
            ascending = false
        }
    }

    private var inlineSegmented: some View {
        HStack(spacing: 2) {
            ForEach(ShelfSort.allCases, id: \.self) { option in
                segment(option)
            }
        }
        .padding(.horizontal, 3)
        .background {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(LibraryPalette.panel)
                .frame(height: 36)
        }
        .animation(reduced ? nil : LibraryMotion.touch, value: sort)
        .animation(reduced ? nil : LibraryMotion.touch, value: ascending)
    }

    private func segment(_ option: ShelfSort) -> some View {
        let active = sort == option
        let isHovered = hovered == option && !active
        return Button { select(option) } label: {
            HStack(spacing: 5) {
                Text(option.label)
                    .font(.system(size: 13, weight: active ? .semibold : .medium))
                    .lineLimit(1)
                if active {
                    Image(systemName: "arrow.down")
                        .font(.system(size: 10, weight: .bold))
                        .rotationEffect(.degrees(ascending ? 180 : 0))
                        .opacity(0.84)
                        .transition(reduced ? .opacity : .scale(scale: 0.72).combined(with: .opacity))
                }
            }
            .foregroundStyle(active ? LibraryPalette.pine : (isHovered ? LibraryPalette.ink : LibraryPalette.muted))
            .padding(.horizontal, 11)
            .frame(height: 30)
            .background {
                if active {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(LibraryPalette.surface)
                        .overlay {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(LibraryPalette.ink.opacity(0.07), lineWidth: 0.5)
                        }
                        .shadow(color: .black.opacity(0.09), radius: 2, y: 1)
                        .matchedGeometryEffect(id: "shelfSort", in: selection)
                } else if isHovered {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(LibraryPalette.surface.opacity(0.45))
                }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .onHover { inside in
            hovered = inside ? option : (hovered == option ? nil : hovered)
        }
        .help(active
              ? "当前按\(option.label)排序（\(option.orderLabel(ascending: ascending))），再次点击切换顺序"
              : "按\(option.label)排序")
        .accessibilityLabel(active ? "\(option.label)，\(option.orderLabel(ascending: ascending))" : option.label)
        .accessibilityHint(active ? "再次点按切换正序或倒序" : "切换为按\(option.label)排序")
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private var compactMenu: some View {
        Menu {
            Section("排序方式") {
                ForEach(ShelfSort.allCases, id: \.self) { option in
                    Button { select(option) } label: {
                        if sort == option { Label(option.label, systemImage: "checkmark") }
                        else { Text(option.label) }
                    }
                }
            }
            Section("顺序") {
                Button { ascending = false } label: {
                    if !ascending { Label(sort.orderLabel(ascending: false), systemImage: "checkmark") }
                    else { Text(sort.orderLabel(ascending: false)) }
                }
                Button { ascending = true } label: {
                    if ascending { Label(sort.orderLabel(ascending: true), systemImage: "checkmark") }
                    else { Text(sort.orderLabel(ascending: true)) }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "arrow.down")
                    .font(.system(size: 10, weight: .bold))
                    .rotationEffect(.degrees(ascending ? 180 : 0))
                Text(sort.compactLabel)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .opacity(0.65)
            }
            .foregroundStyle(LibraryPalette.pine)
            .padding(.horizontal, 9)
            .frame(height: 30)
            .background(LibraryPalette.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(LibraryPalette.ink.opacity(0.07), lineWidth: 0.5)
            }
            .shadow(color: .black.opacity(0.08), radius: 2, y: 1)
            .padding(3)
            .background(LibraryPalette.panel, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .animation(reduced ? nil : LibraryMotion.touch, value: ascending)
        .help("排序：\(sort.label)（\(sort.orderLabel(ascending: ascending))）")
        .accessibilityLabel("排序方式，当前按\(sort.label)，\(sort.orderLabel(ascending: ascending))")
    }
}

struct ShelfLayoutPicker: View {
    @Binding var list: Bool
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Namespace private var selection

    var body: some View {
        HStack(spacing: 2) {
            option(false, "square.grid.2x2.fill", "封面视图")
            option(true, "list.bullet", "列表视图")
        }
        .padding(3).background(LibraryPalette.panel, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .animation(reduced ? nil : LibraryMotion.touch, value: list)
    }

    private func option(_ value: Bool, _ symbol: String, _ label: String) -> some View {
        Button { list = value } label: {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(list == value ? LibraryPalette.pine : LibraryPalette.muted)
                .frame(width: 37, height: 30)
                .background {
                    if list == value {
                        RoundedRectangle(cornerRadius: 8, style: .continuous).fill(LibraryPalette.surface)
                            .overlay {
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(LibraryPalette.ink.opacity(0.07), lineWidth: 0.5)
                            }
                            .shadow(color: .black.opacity(0.09), radius: 2, y: 1)
                            .matchedGeometryEffect(id: "layout", in: selection)
                    }
                }
                .contentShape(Rectangle())
        }
        .accessibilityLabel(label).help(label)
        .accessibilityAddTraits(list == value ? .isSelected : [])
    }
}
