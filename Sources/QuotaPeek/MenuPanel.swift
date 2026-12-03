import SwiftUI
import AppKit
import QuotaPeekCore

extension Provider {
    var tint: Color { switch self { case .codex: return .indigo; case .minimax: return .teal; case .deepseek: return .blue; case .antigravity: return .purple } }
}

struct MenuPanel: View {
    @ObservedObject var model: AppModel
    @State private var contentHeight: CGFloat = 1
    @State private var reorder: ReorderDrag?
    @State private var cardFrames: [Provider: CGRect] = [:]
    private var maximumCardsHeight: CGFloat {
        max(120, (NSScreen.main?.visibleFrame.height ?? 800) - 150)
    }
    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            VStack(spacing: 0) {
                HStack {
                    Text(verbatim: "QuotaPeek").font(.system(size: 20, weight: .semibold))
                    Spacer()
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable()
                        .renderingMode(.original)
                        .scaledToFit()
                        .frame(width: 36, height: 36)
                        .accessibilityHidden(true)
                }.padding(.horizontal, 18).padding(.top, 18).padding(.bottom, 14)
                ScrollView {
                    VStack(spacing: 10) {
                        let cards = model.visibleCards()
                        if cards.isEmpty {
                            EmptyGuideCard()
                        } else {
                            ForEach(cards) { provider in
                                let isDragged = reorder?.provider == provider
                                ProviderCard(model: model, provider: provider, now: context.date)
                                    .offset(y: reorderOffset(for: provider))
                                    .scaleEffect(isDragged ? 1.03 : 1)
                                    .shadow(color: isDragged ? Color.black.opacity(0.28) : Color.clear, radius: 9, y: 3)
                                    .zIndex(isDragged ? 1 : 0)
                                    .background(GeometryReader { geometry in
                                        Color.clear.preference(key: CardFrameKey.self, value: [provider: geometry.frame(in: .named("cardList"))])
                                    })
                                    .animation(.spring(response: 0.28, dampingFraction: 0.85), value: reorder?.targetIndex)
                                    .animation(.spring(response: 0.28, dampingFraction: 0.85), value: model.visibleCards())
                                    .gesture(reorderGesture(for: provider))
                            }
                            if cards.count > 1 {
                                Text(L10n.text("拖动卡片可调整顺序"))
                                    .font(.system(size: 10)).foregroundStyle(.tertiary)
                                    .frame(maxWidth: .infinity)
                                    .accessibilityHidden(true)
                            }
                        }
                    }
                    .coordinateSpace(name: "cardList")
                    .padding(.horizontal, 14).padding(.bottom, 8)
                    .fixedSize(horizontal: false, vertical: true)
                    .onPreferenceChange(CardFrameKey.self) { cardFrames = $0 }
                    .background(GeometryReader { geometry in
                        Color.clear.preference(key: CardsHeightKey.self, value: geometry.size.height)
                    })
                }.frame(height: min(contentHeight, maximumCardsHeight))
                    .onPreferenceChange(CardsHeightKey.self) { height in
                        let rounded = ceil(height)
                        if rounded > 0 && abs(contentHeight - rounded) > 0.5 {
                            var transaction = Transaction(animation: nil)
                            transaction.disablesAnimations = true
                            withTransaction(transaction) { contentHeight = rounded }
                        }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .scrollIndicators(.hidden)
                    .focusable(false)
                Divider()
                HStack(spacing: 14) {
                    Button { model.refresh() } label: { Label(L10n.text("刷新"), systemImage: "arrow.clockwise") }
                        .focusable(false)
                        .disabled(model.isDemo || model.coordinator.states.values.allSatisfy { !$0.configured || $0.isRefreshing })
                        .help(L10n.text("刷新已配置的平台"))
                    Spacer()
                    Button { model.openSettings() } label: { Label(L10n.text("设置"), systemImage: "gearshape") }
                        .focusable(false)
                    Button { model.shutdown(); NSApp.terminate(nil) } label: { Image(systemName: "power") }
                        .focusable(false)
                        .help(L10n.text("退出 QuotaPeek")).accessibilityLabel(L10n.text("退出 QuotaPeek"))
                }.buttonStyle(.borderless).font(.system(size: 12)).padding(.horizontal, 18).padding(.vertical, 12)
            }
            .frame(width: 380)
            .environment(\.locale, L10n.locale)
            .focusEffectDisabled()
            .disclosureGroupStyle(NonFocusableDisclosureStyle())
            .background(MenuBackdrop())
        }
    }
    // MARK: - 拖拽排序（空槽补位活排序）

    private func reorderGesture(for provider: Provider) -> some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .named("cardList"))
            .onChanged { value in
                if var drag = reorder, drag.provider == provider {
                    drag.translation = value.translation.height
                    // 空槽跟随被拖卡片中心：落入哪个槽位范围，空槽就移到哪
                    let center = drag.slotFrames[drag.fromIndex].midY + drag.translation
                    if let hit = drag.slotFrames.firstIndex(where: { center >= $0.minY && center <= $0.maxY }) {
                        drag.targetIndex = hit
                    } else if center < drag.slotFrames[0].minY {
                        drag.targetIndex = 0
                    } else if center > drag.slotFrames[drag.slotFrames.count - 1].maxY {
                        drag.targetIndex = drag.slotFrames.count - 1
                    }
                    reorder = drag
                } else if reorder == nil {
                    let cards = model.visibleCards()
                    guard cards.count > 1, let from = cards.firstIndex(of: provider),
                          cardFrames[provider] != nil, cards.allSatisfy({ cardFrames[$0] != nil }) else { return }
                    reorder = ReorderDrag(provider: provider, originalOrder: cards, fromIndex: from,
                        slotFrames: cards.compactMap { cardFrames[$0] }, targetIndex: from,
                        translation: value.translation.height)
                }
            }
            .onEnded { _ in
                guard let drag = reorder else { return }
                if drag.targetIndex == drag.fromIndex {
                    // 未换出原槽位：剩余残距以弹簧回落
                    reorder = nil
                    return
                }
                var cards = drag.originalOrder
                cards.insert(cards.remove(at: drag.fromIndex), at: drag.targetIndex)
                // 落位与清偏移必须同一事务：否则让位偏移先弹回、顺序提交再瞬移，呈现为一次弹开回弹
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    reorder = nil
                    model.setCardOrder(cards)
                }
            }
    }

    /// 被拖卡片跟手（纯手指位移）；其余卡片围绕空槽各让一位，动画由 .animation(value: targetIndex) 驱动。
    private func reorderOffset(for provider: Provider) -> CGFloat {
        guard let drag = reorder else { return 0 }
        if drag.provider == provider { return drag.translation }
        guard let index = drag.originalOrder.firstIndex(of: provider) else { return 0 }
        let from = drag.fromIndex, gap = drag.targetIndex
        if from < gap && index > from && index <= gap {
            return drag.slotFrames[index - 1].minY - drag.slotFrames[index].minY
        }
        if from > gap && index >= gap && index < from {
            return drag.slotFrames[index + 1].minY - drag.slotFrames[index].minY
        }
        return 0
    }
}

private struct MenuBackdrop: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let dark = colorScheme == .dark
        ZStack {
            Color(nsColor: .windowBackgroundColor)
            if !reduceTransparency {
                GeometryReader { geometry in
                    ZStack {
                        LinearGradient(
                            colors: dark
                                ? [Color(red: 0.12, green: 0.13, blue: 0.28), Color(red: 0.07, green: 0.13, blue: 0.20)]
                                : [Color(red: 0.89, green: 0.91, blue: 0.98), Color(red: 0.96, green: 0.93, blue: 0.94)],
                            startPoint: .topLeading, endPoint: .bottomTrailing
                        )
                        colorCloud(
                            dark ? Color(red: 0.43, green: 0.26, blue: 0.72) : Color(red: 0.69, green: 0.66, blue: 0.94),
                            size: geometry.size, width: 1.4, height: 0.7, x: 0.05, y: 0.18
                        )
                        colorCloud(
                            dark ? Color(red: 0.08, green: 0.46, blue: 0.57) : Color(red: 0.54, green: 0.84, blue: 0.91),
                            size: geometry.size, width: 1.3, height: 0.85, x: 1.05, y: 0.48
                        )
                        colorCloud(
                            dark ? Color(red: 0.48, green: 0.24, blue: 0.43) : Color(red: 0.99, green: 0.76, blue: 0.67),
                            size: geometry.size, width: 1.5, height: 0.6, x: 0.25, y: 1.04
                        )
                    }
                    .clipped()
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func colorCloud(_ color: Color, size: CGSize, width: CGFloat, height: CGFloat, x: CGFloat, y: CGFloat) -> some View {
        Rectangle()
            .fill(RadialGradient(colors: [color.opacity(0.8), color.opacity(0.5), color.opacity(0.12), color.opacity(0)],
                                 center: .center, startRadius: 0, endRadius: size.width * width / 2))
            .frame(width: size.width * width, height: size.width * width)
            .scaleEffect(x: 1, y: size.height * height / (size.width * width))
            .position(x: size.width * x, y: size.height * y)
    }
}

private struct ProviderCard: View {
    @ObservedObject var model: AppModel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let provider: Provider
    let now: Date
    private var state: ProviderState { model.coordinator.states[provider] ?? ProviderState() }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 9) {
                ProviderIcon(provider: provider)
                    .frame(width: 29, height: 29)
                VStack(alignment: .leading, spacing: 2) {
                    Text(provider.title).font(.system(size: 13, weight: .semibold))
                    if let snapshot = state.snapshot {
                        Text(snapshot.accountLabel).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                if state.isRefreshing {
                    ProgressView().controlSize(.mini).help(L10n.text("正在刷新"))
                } else if let snapshot = state.snapshot {
                    Text(updatedLabel(snapshot.fetchedAt)).font(.system(size: 10)).foregroundStyle(.secondary)
                }
            }
            if let issue = state.issue {
                Label(issue.errorDescription ?? L10n.text("读取失败"), systemImage: "exclamationmark.circle")
                    .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            if let snapshot = state.snapshot {
                if state.isStale(at: now) {
                    Text(L10n.text("旧数据 · 最近更新 %1$@", String(snapshot.fetchedAt.formatted(date: .omitted, time: .shortened))))
                        .font(.caption2).foregroundStyle(.orange)
                }
                ForEach(snapshot.metrics.filter { !$0.isExtra }) { metric in
                    MetricRow(model: model, provider: provider, metric: metric, now: now)
                }
                let extras = snapshot.metrics.filter(\.isExtra)
                if !extras.isEmpty {
                    DisclosureGroup(snapshot.metrics.allSatisfy(\.isExtra) ? L10n.text("额度详情") : L10n.text("其他额度（%1$@）", String(extras.count))) {
                        VStack(spacing: 12) {
                            ForEach(extras) { metric in MetricRow(model: model, provider: provider, metric: metric, now: now) }
                        }.padding(.top, 8)
                    }.font(.caption).foregroundStyle(.secondary)
                }
            } else {
                HStack {
                    Text(state.isRefreshing ? L10n.text("正在读取额度…") : (state.configured ? L10n.text("尚无额度数据") : L10n.text("连接后显示剩余额度")))
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if !state.isRefreshing {
                        Button(state.configured ? L10n.text("重试") : L10n.text("配置")) {
                            if state.configured { model.coordinator.refresh(provider, force: true) }
                            else { model.openSettings() }
                        }.controlSize(.small).focusable(false)
                    }
                }.padding(.vertical, 4)
            }
            if state.issue == .authentication {
                Button(L10n.text("更新登录或 Key")) { model.openSettings() }.font(.caption).buttonStyle(.link).focusable(false)
            }
        }
        .padding(13)
        .background(menuCardBackground(colorScheme: colorScheme, reduceTransparency: reduceTransparency),
                    in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.06), lineWidth: 1))
        .accessibilityAction(named: L10n.text("上移")) { model.moveCard(provider, offset: -1) }
        .accessibilityAction(named: L10n.text("下移")) { model.moveCard(provider, offset: 1) }
    }
    private func updatedLabel(_ date: Date) -> String {
        let minutes = max(0, Int(now.timeIntervalSince(date) / 60))
        if minutes == 0 { return L10n.text("刚刚更新") }
        if minutes < 60 { return L10n.text("%1$@分钟前", String(minutes)) }
        if minutes < 1440 { return L10n.text("%1$@小时前", String(minutes / 60)) }
        return L10n.text("%1$@天前", String(minutes / 1440))
    }
}

private func menuCardBackground(colorScheme: ColorScheme, reduceTransparency: Bool) -> Color {
    if reduceTransparency { return Color(nsColor: .controlBackgroundColor) }
    if colorScheme == .dark { return Color(red: 0.105, green: 0.12, blue: 0.18).opacity(0.92) }
    return Color.white.opacity(0.88)
}

private struct EmptyGuideCard: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    var body: some View {
        VStack(spacing: 7) {
            HStack(spacing: 12) {
                ForEach(Provider.allCases) { provider in
                    ProviderIcon(provider: provider)
                }
            }
            Text(L10n.text("尚未连接服务商")).font(.system(size: 13, weight: .semibold))
            Text(L10n.text("连接服务商后，额度卡片会显示在这里。"))
                .font(.caption).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 20).padding(.horizontal, 13)
        .background(menuCardBackground(colorScheme: colorScheme, reduceTransparency: reduceTransparency),
                    in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.06), lineWidth: 1))
    }
}

private struct MetricRow: View {
    @ObservedObject var model: AppModel
    let provider: Provider
    let metric: Metric
    let now: Date
    private var pinned: Bool { model.preferences.pinnedProvider == provider && model.preferences.pinnedMetric == metric.id }
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline) {
                Text(metric.title).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2)
                Spacer(minLength: 4)
                Text(metric.displayValue).font(.system(size: metric.balance == nil ? 13 : 21, weight: .semibold, design: .rounded))
                    .monospacedDigit().foregroundStyle(metric.hasExpired(at: now) ? Color.secondary : Color.primary)
                Button { model.pin(provider, metric: metric) } label: {
                    Image(systemName: pinned ? "pin.fill" : "pin").font(.system(size: 10))
                        .foregroundStyle(pinned ? provider.tint : Color.secondary.opacity(0.65))
                }.buttonStyle(.plain)
                    .focusable(false)
                    .focusEffectDisabled()
                    .help(pinned ? L10n.text("取消在状态栏显示") : L10n.text("将%1$@的%2$@显示在菜单栏", String(provider.title), String(metric.title)))
                    .accessibilityLabel(pinned ? L10n.text("取消在状态栏显示") : L10n.text("将%1$@的%2$@显示在菜单栏", String(provider.title), String(metric.title)))
            }
            if let percent = metric.remainingPercent {
                GeometryReader { geometry in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.primary.opacity(0.07))
                        Capsule().fill(metric.hasExpired(at: now) ? Color.gray : (percent <= model.preferences.quotaThreshold ? .orange : provider.tint))
                            .frame(width: geometry.size.width * max(0, min(100, percent)) / 100)
                    }
                }.frame(height: 4).padding(.vertical, 3)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(metric.title + metric.displayValue)
            }
            if pinned || metric.resetLabel(at: now) != nil {
                HStack {
                    if pinned {
                        Text(L10n.text("正在状态栏显示")).foregroundStyle(provider.tint)
                    }
                    Spacer(minLength: 4)
                    if let reset = metric.resetLabel(at: now) {
                        Text(reset).foregroundStyle(metric.hasExpired(at: now) ? .orange : .secondary)
                    }
                }.font(.system(size: 10))
            }
            if let balance = metric.balance {
                if !balance.isAvailable {
                    Text(balance.total <= 0 ? L10n.text("余额已用尽") : L10n.text("余额不可用于 API 调用")).font(.caption2).foregroundStyle(.orange)
                }
                if balance.granted > 0 && balance.granted < balance.total {
                    Text(L10n.text("其中赠金 %1$@", balance.formatted(balance.granted)))
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                }
            }
        }
    }
}

private struct NonFocusableDisclosureStyle: DisclosureGroupStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                // 避免内容退场动画与菜单窗口缩高交错。
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) { configuration.isExpanded.toggle() }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: configuration.isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .frame(width: 10)
                    configuration.label
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable(false)
            .focusEffectDisabled()
            if configuration.isExpanded {
                configuration.content
                    .transition(.identity)
            }
        }
    }
}

/// 一次拖拽的空槽补位状态：数据顺序在拖动全程不变，松手才提交；
/// 槽位范围按下时冻结，被拖卡片纯跟手，其余卡片按空槽位置各让一位。
private struct ReorderDrag {
    let provider: Provider
    let originalOrder: [Provider]
    let fromIndex: Int
    let slotFrames: [CGRect]
    var targetIndex: Int
    var translation: CGFloat
}

private struct CardFrameKey: PreferenceKey {
    static var defaultValue: [Provider: CGRect] = [:]
    static func reduce(value: inout [Provider: CGRect], nextValue: () -> [Provider: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

private struct CardsHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}
