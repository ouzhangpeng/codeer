import AppKit
import SwiftUI

// MARK: - 面板控制器（会话同步同款：独立 NSPanel、失焦不关、浅色圆角、⌘W）

final class CreditPanelController: NSObject, NSWindowDelegate {
    private static let frameKey = "codeer.creditPanel.frame"

    private let panel: NSPanel
    private let model: CreditPanelModel
    private var placed = false

    init(model: CreditPanelModel) {
        self.model = model
        let initialSize = NSSize(width: 560, height: 520)
        self.panel = DraggablePanel(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: [.borderless, .resizable, .nonactivatingPanel, .hudWindow],
            backing: .buffered,
            defer: false
        )
        super.init()
        panel.title = "积分看板"
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.minSize = NSSize(width: 480, height: 400)
        panel.delegate = self
        let host = DraggableHostingView(rootView: CreditPanelView(model: model))
        host.wantsLayer = true
        host.layer?.cornerRadius = 10
        host.layer?.masksToBounds = true
        host.layer?.backgroundColor = NSColor(white: 0.97, alpha: 1.0).cgColor
        panel.contentView = host
        model.onClose = { [weak self] in self?.panel.orderOut(nil) }
    }

    /// 首次显示居中偏上；之后沿用用户拖动/缩放后的位置
    func show() {
        let fallback = panel.frame.size
        if !placed || !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(panel.frame) }) {
            let frame = PanelPlacement.restore(key: Self.frameKey, fallbackSize: fallback, minSize: panel.minSize)
            panel.setFrame(frame, display: true)
            placed = true
        }
        if panel.isVisible {
            panel.orderFrontRegardless()
        } else {
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.14
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 1
            }
        }
        panel.makeKey()
        // 面板复用（关闭只是 orderOut），onAppear 只在首次触发 → 每次打开都主动刷新
        model.reload(force: true)
    }

    func windowDidMove(_ notification: Notification) {
        PanelPlacement.save(panel.frame, key: Self.frameKey)
    }

    func windowDidResize(_ notification: Notification) {
        PanelPlacement.save(panel.frame, key: Self.frameKey)
    }
}

// MARK: - 面板数据模型

final class CreditPanelModel: ObservableObject {
    struct Row: Identifiable {
        let id: String            // uid
        let displayName: String
        let enterpriseName: String?
        let credits: Double
        let totalDosage: Double
        let segments: [CreditSegment]
        let enterprise: EnterpriseQuota?
        let error: String?
    }

    struct ExpiringItem: Identifiable {
        let id: String            // uid|source|date
        let displayName: String
        let source: String
        let remaining: Double
        let date: Date
    }

    struct ScopeOption: Identifiable {
        let id: String
        let title: String
    }

    static let allScope = "__all__"

    @Published var rows: [Row] = []
    @Published var expiring: [ExpiringItem] = []
    /// 未来 7 天（含今天）会过期的积分总数
    @Published var expiring7Days: Double = 0
    /// 24 小时内会过期的积分总数
    @Published var expiring24h: Double = 0
    @Published var totalCredits: Double = 0
    @Published var usageDays: [UsageDay] = []
    @Published var usageModels: [(model: String, credit: Double)] = []
    @Published var usageRecent: [UsageRow] = []
    @Published var usageTotal: Double = 0
    @Published var usageDaysWindow: Int = 7
    /// 用量统计的账号口径：allScope = 全部合并，否则为单账号 uid
    @Published var usageScope: String = CreditPanelModel.allScope
    @Published var usageScopes: [ScopeOption] = []
    @Published var loading = false
    @Published var statusText = "正在加载…"
    var onClose: (() -> Void)?

    private var usageByUID: [String: UsageAggregate] = [:]
    private var usageOrder: [String] = []

    func reload(force: Bool) {
        guard !loading else { return }
        loading = true
        statusText = "正在查询各账号积分…"
        let window = usageDaysWindow
        Task { [weak self] in
            guard let self else { return }
            let startedAt = Date()
            let (accounts, usage) = await CreditService.shared.fetchAll(days: window)
            await MainActor.run { [weak self] in
                guard let self else { return }
                var rows: [Row] = []
                var expiring: [ExpiringItem] = []
                var total = 0.0
                var expiring7 = 0.0
                var expiring24h = 0.0
                let threshold = Date().addingTimeInterval(30 * 24 * 3600)
                // 未来 7 天（含今天）按自然日：从今天 00:00 起 7 个自然日，即 [今天00:00, 第7天24:00)
                let startOfToday = Calendar.current.startOfDay(for: Date())
                let threshold7 = Calendar.current.date(byAdding: .day, value: 7, to: startOfToday)
                    ?? Date().addingTimeInterval(7 * 24 * 3600)
                // 24 小时内：从当前时刻起 24 小时（滚动窗口）
                let threshold24h = Date().addingTimeInterval(24 * 3600)
                for acc in accounts {
                    rows.append(Row(
                        id: acc.uid, displayName: acc.displayName,
                        enterpriseName: acc.enterpriseName,
                        credits: acc.credits, totalDosage: acc.totalDosage,
                        segments: acc.segments, enterprise: acc.enterprise,
                        error: acc.error
                    ))
                    total += acc.credits
                    for seg in acc.segments {
                        guard let date = seg.expiresAt, seg.remaining > 0 else { continue }
                        if date <= threshold24h { expiring24h += seg.remaining }
                        if date < threshold7 { expiring7 += seg.remaining }
                        if date <= threshold {
                            expiring.append(ExpiringItem(
                                id: "\(acc.uid)|\(seg.source)|\(date.timeIntervalSince1970)",
                                displayName: acc.displayName, source: seg.source,
                                remaining: seg.remaining, date: date
                            ))
                        }
                    }
                }
                expiring.sort { $0.date < $1.date }
                self.rows = rows
                // 只展示最近过期的 3 条
                self.expiring = Array(expiring.prefix(3))
                self.expiring7Days = (expiring7 * 100).rounded() / 100
                self.expiring24h = (expiring24h * 100).rounded() / 100
                self.totalCredits = (total * 100).rounded() / 100
                // 用量：缓存各账号聚合并按所选口径重算
                self.usageByUID = usage
                self.usageOrder = accounts.map(\.uid)
                self.usageScopes = [ScopeOption(id: Self.allScope, title: "全部账号")]
                    + accounts.map { ScopeOption(id: $0.uid, title: $0.displayName) }
                if !self.usageScopes.contains(where: { $0.id == self.usageScope }) {
                    self.usageScope = Self.allScope
                }
                self.recomputeUsage()
                self.loading = false
                let elapsed = Int(Date().timeIntervalSince(startedAt) * 1000)
                self.statusText = "已查询 \(rows.count) 个账号（\(elapsed)ms）"
            }
        }
    }

    func setWindow(_ days: Int) {
        guard usageDaysWindow != days else { return }
        usageDaysWindow = days
        reload(force: true)
    }

    func setScope(_ scope: String) {
        guard usageScope != scope else { return }
        usageScope = scope
        recomputeUsage()
    }

    /// 按当前口径合并用量（全部账号求和 / 单账号原样）
    private func recomputeUsage() {
        let aggregates: [UsageAggregate] = usageScope == Self.allScope
            ? usageOrder.compactMap { usageByUID[$0] }
            : (usageByUID[usageScope].map { [$0] } ?? [])

        var dayMap: [String: (credit: Double, count: Int)] = [:]
        var modelMap: [String: Double] = [:]
        var total = 0.0
        var recent: [UsageRow] = []
        for agg in aggregates {
            for day in agg.days {
                let cur = dayMap[day.date] ?? (0, 0)
                dayMap[day.date] = (cur.credit + day.credit, cur.count + day.requests)
            }
            for m in agg.models { modelMap[m.model, default: 0] += m.credit }
            recent.append(contentsOf: agg.recent)
            total += agg.total
        }
        usageDays = dayMap.keys.sorted().map {
            UsageDay(date: $0, credit: (dayMap[$0]!.credit * 100).rounded() / 100, requests: dayMap[$0]!.count)
        }
        usageModels = modelMap.map { (model: $0.key, credit: $0.value) }.sorted { $0.credit > $1.credit }
        usageRecent = Array(recent.sorted { $0.time > $1.time }.prefix(12))
        usageTotal = (total * 100).rounded() / 100
    }
}

// MARK: - SwiftUI 视图

struct CreditPanelView: View {
    @ObservedObject var model: CreditPanelModel

    private static let bgDeep   = Color(white: 0.97)
    private static let bgRow    = Color.white
    private static let textMain = Color(white: 0.10)
    private static let textSub  = Color(white: 0.40)
    private static let textMuted = Color(white: 0.55)
    private static let divider  = Color(white: 0.85)
    private static let accent   = Color(red: 40 / 255, green: 184 / 255, blue: 148 / 255)   // CodeBuddy 品牌绿
    private static let warn     = Color.orange

    private static let dayFmt: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "MM-dd"; return f
    }()
    private static let timeFmt: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "MM-dd HH:mm"; return f
    }()
    private static let fullFmt: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; return f
    }()

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().background(Self.divider)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    accountSection
                    if !model.expiring.isEmpty { expiringSection }
                    usageSection
                }
                .padding(14)
            }
            Divider().background(Self.divider)
            footer
        }
        .frame(minWidth: 480, minHeight: 400)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Self.bgDeep)
        )
        .preferredColorScheme(.light)
        .background(
            Button("") { model.onClose?() }
                .keyboardShortcut("w", modifiers: .command)
                .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
        )
    }

    // 刷新按钮
    private var refreshButton: some View {
        Button {
            model.reload(force: true)
        } label: {
            Image(systemName: "arrow.clockwise")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(model.loading ? Self.textMuted : Self.textSub)
        }
        .buttonStyle(.plain)
        .disabled(model.loading)
        .help("刷新")
    }

    // 标题栏
    private var header: some View {
        HStack(spacing: 8) {
            MacCloseButton { model.onClose?() }.help("关闭（⌘W）")
            Text("积分看板")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Self.textMain)
            Spacer()
            Text(model.loading ? "查询中…" : model.statusText)
                .font(.system(size: 11))
                .foregroundStyle(Self.textSub)
            refreshButton
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .padding(.bottom, 8)
        .background(Self.bgDeep)
    }

    // 账号积分区
    private var accountSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("账号积分")
            ForEach(model.rows) { row in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(row.displayName)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(Self.textMain)
                        if let ent = row.enterpriseName {
                            Text(ent)
                                .font(.system(size: 10))
                                .foregroundStyle(Self.accent)
                                .lineLimit(1)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Self.accent.opacity(0.12)))
                        }
                        Spacer()
                        if let err = row.error {
                            Text("查询失败：\(err)")
                                .font(.system(size: 11))
                                .foregroundStyle(Self.warn)
                                .lineLimit(1)
                        } else {
                            Text("剩余")
                                .font(.system(size: 10))
                                .foregroundStyle(Self.textMuted)
                            Text("\(row.credits, specifier: "%.2f")")
                                .font(.system(size: 14, weight: .semibold, design: .rounded))
                                .foregroundStyle(Self.accent)
                        }
                    }
                    if row.error == nil {
                        // 用量进度条（已用占比；企业账号已用量取企业周期已用）
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Self.divider)
                                Capsule().fill(Self.accent.opacity(0.7))
                                    .frame(width: geo.size.width * usedRatio(row))
                            }
                        }
                        .frame(height: 5)
                        detailLine(row)
                    }
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Self.bgRow))
            }
            if !model.rows.isEmpty {
                HStack {
                    Text("总剩余积分")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Self.textMain)
                    Spacer()
                    Text("\(model.totalCredits, specifier: "%.2f")")
                        .font(.system(size: 15, weight: .bold, design: .rounded))
                        .foregroundStyle(Self.accent)
                }
                .padding(.horizontal, 4)
                HStack {
                    Text("24 小时内过期")
                        .font(.system(size: 12))
                        .foregroundStyle(Self.textSub)
                    Spacer()
                    Text("\(model.expiring24h, specifier: "%.0f") 分")
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .foregroundStyle(model.expiring24h > 0 ? Self.warn : Self.textMuted)
                }
                .padding(.horizontal, 4)
                HStack {
                    Text("未来 7 天过期")
                        .font(.system(size: 12))
                        .foregroundStyle(Self.textSub)
                    Spacer()
                    Text("\(model.expiring7Days, specifier: "%.0f") 分")
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .foregroundStyle(model.expiring7Days > 0 ? Self.warn : Self.textMuted)
                }
                .padding(.horizontal, 4)
            }
        }
    }

    /// 已用占比：个人累计已用 + 企业周期已用
    private func usedRatio(_ row: CreditPanelModel.Row) -> Double {
        let used = row.totalDosage + (row.enterprise?.used ?? 0)
        let sum = row.credits + used
        guard sum > 0 else { return 0 }
        return min(max(used / sum, 0), 1)
    }

    /// 账号卡片补充说明：企业账号给额度/已用/周期，个人账号给累计已用与积分段数
    @ViewBuilder
    private func detailLine(_ row: CreditPanelModel.Row) -> some View {
        if let ent = row.enterprise {
            let pct = ent.limit > 0 ? ent.used / ent.limit * 100 : 0
            HStack(spacing: 6) {
                Text("企业额度")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Self.textSub)
                Text("已用 \(ent.used, specifier: "%.2f") / \(ent.limit, specifier: "%.0f")（\(pct, specifier: "%.1f")%）")
                    .font(.system(size: 10))
                    .foregroundStyle(Self.textMuted)
                Spacer()
                Text(cycleText(ent))
                    .font(.system(size: 10))
                    .foregroundStyle(Self.textMuted)
                    .lineLimit(1)
            }
        } else {
            let personalLeft = row.credits
            let segText = row.segments.isEmpty ? "无有效积分段" : "\(row.segments.count) 个积分段"
            HStack(spacing: 6) {
                Text("余额 \(personalLeft, specifier: "%.2f") · 累计已用 \(row.totalDosage, specifier: "%.0f")")
                    .font(.system(size: 10))
                    .foregroundStyle(Self.textMuted)
                Spacer()
                Text(segText)
                    .font(.system(size: 10))
                    .foregroundStyle(Self.textMuted)
            }
        }
    }

    private func cycleText(_ ent: EnterpriseQuota) -> String {
        if let reset = ent.cycleReset {
            let start = ent.cycleStart.map { Self.dayFmt.string(from: $0) } ?? ""
            let end = Self.dayFmt.string(from: reset.addingTimeInterval(-1))
            return start.isEmpty ? "\(Self.dayFmt.string(from: reset)) 重置" : "周期 \(start) ~ \(end) · \(Self.dayFmt.string(from: reset)) 重置"
        }
        return "按企业周期"
    }

    // 过期提醒区
    private var expiringSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("即将过期（30 天内）")
            ForEach(model.expiring) { item in
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(Self.warn)
                    Text("\(item.displayName) · \(item.source)")
                        .font(.system(size: 12))
                        .foregroundStyle(Self.textMain)
                        .lineLimit(1)
                    Spacer()
                    Text("\(item.remaining, specifier: "%.0f") 分")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Self.warn)
                    Text(Self.fullFmt.string(from: item.date))
                        .font(.system(size: 11))
                        .foregroundStyle(Self.textSub)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Self.warn.opacity(0.08)))
            }
        }
    }

    // 用量统计区
    private var usageSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                sectionTitle("用量统计")
                Spacer()
                if model.usageScopes.count > 2 {
                    Picker("", selection: Binding(
                        get: { model.usageScope },
                        set: { model.setScope($0) }
                    )) {
                        ForEach(model.usageScopes) { scope in
                            Text(scope.title).tag(scope.id)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .controlSize(.small)
                    .frame(width: 130)
                }
                Picker("", selection: Binding(
                    get: { model.usageDaysWindow },
                    set: { model.setWindow($0) }
                )) {
                    Text("近 7 天").tag(7)
                    Text("近 30 天").tag(30)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 130)
                .controlSize(.small)
            }
            if model.usageDays.isEmpty {
                Text("所选时间范围内无用量记录")
                    .font(.system(size: 12))
                    .foregroundStyle(Self.textMuted)
                    .padding(.vertical, 8)
            } else {
                // 按日柱状图
                HStack(alignment: .bottom, spacing: 4) {
                    ForEach(model.usageDays, id: \.date) { day in
                        VStack(spacing: 2) {
                            Text("\(day.credit, specifier: "%.0f")")
                                .font(.system(size: 8))
                                .foregroundStyle(Self.textMuted)
                            RoundedRectangle(cornerRadius: 2)
                                .fill(Self.accent.opacity(0.75))
                                .frame(height: max(4, barHeight(day.credit)))
                            Text(String(day.date.suffix(5)))
                                .font(.system(size: 7))
                                .foregroundStyle(Self.textMuted)
                        }
                        .frame(maxWidth: .infinity)
                        .help("\(day.date)：\(day.credit, specifier: "%.2f") 积分 / \(day.requests) 次请求")
                    }
                }
                .frame(height: 96)
                // 按模型 Top
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(model.usageModels, id: \.model) { m in
                        HStack {
                            Text(m.model)
                                .font(.system(size: 11))
                                .foregroundStyle(Self.textSub)
                                .lineLimit(1)
                            Spacer()
                            Text("\(m.credit, specifier: "%.2f")")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(Self.textMain)
                        }
                    }
                }
                // 最近逐条明细（时间 / 模型 / 消耗积分）
                if !model.usageRecent.isEmpty {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("最近明细")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Self.textSub)
                        ForEach(Array(model.usageRecent.enumerated()), id: \.offset) { _, item in
                            HStack(spacing: 8) {
                                Text(Self.timeFmt.string(from: item.time))
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(Self.textMuted)
                                Text(item.model.isEmpty ? "未知模型" : item.model)
                                    .font(.system(size: 10))
                                    .foregroundStyle(Self.textSub)
                                    .lineLimit(1)
                                Spacer()
                                Text("\(item.credit, specifier: "%.2f")")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(Self.textMain)
                            }
                        }
                    }
                    .padding(.top, 2)
                }
                Text("合计：\(model.usageTotal, specifier: "%.2f") 积分")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Self.textSub)
            }
        }
    }

    private func barHeight(_ credit: Double) -> CGFloat {
        let maxCredit = model.usageDays.map(\.credit).max() ?? 0
        guard maxCredit > 0 else { return 4 }
        return CGFloat(credit / maxCredit) * 62
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(Self.textSub)
    }

    // 底部（预留）
    private var footer: some View {
        HStack {
            Spacer()
            Text("数据源：workbuddy 积分接口 · 各账号凭快照 token 直查，无需切换")
                .font(.system(size: 10))
                .foregroundStyle(Self.textMuted)
            Spacer()
        }
        .padding(.vertical, 8)
        .background(Self.bgDeep)
    }
}
