import AppKit
import SwiftUI

/// SwiftUI 内容默认不参与窗口拖动；空白背景可拖，控件 / 列表仍正常响应
final class DraggableHostingView<Content: View>: NSHostingView<Content> {
    override var mouseDownCanMoveWindow: Bool { true }
}

/// macOS 27 起 AppKit 不再为 SwiftUI（NSHostingView）内容发起背景拖动，
/// `isMovableByWindowBackground` + `mouseDownCanMoveWindow` 都救不回来（纯 NSView 内容仍可拖）。
/// 这里在窗口层手动接管：
/// - 按下时不拦截，按钮 / 列表 / 弹窗照常收到事件
/// - 移动超过 4pt 才由我们移动窗口（拖拽期间不转发事件，避免列表滚动 / 文字选择）
/// - 拖完吞掉抬起事件，避免在按钮上结束拖动时误触发点击
/// - 如果系统自己已经在移动窗口（老系统原生拖动），立刻交还控制权
final class DraggablePanel: NSPanel {
    private var candidate = false
    private var dragging = false
    private var startOrigin: NSPoint = .zero
    private var startMouse: NSPoint = .zero

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            candidate = isMovableByWindowBackground && isBackgroundHit(event)
            dragging = false
            startOrigin = frame.origin
            startMouse = NSEvent.mouseLocation
            super.sendEvent(event)
        case .leftMouseDragged:
            guard candidate else { super.sendEvent(event); return }
            let dx = NSEvent.mouseLocation.x - startMouse.x
            let dy = NSEvent.mouseLocation.y - startMouse.y
            if !dragging {
                guard hypot(dx, dy) >= 4 else { super.sendEvent(event); return }
                if frame.origin != startOrigin {   // 系统原生拖动已接管
                    candidate = false
                    super.sendEvent(event)
                    return
                }
                dragging = true
            }
            setFrameOrigin(NSPoint(x: startOrigin.x + dx, y: startOrigin.y + dy))
        case .leftMouseUp:
            let wasDragging = dragging
            candidate = false
            dragging = false
            if wasDragging { return }
            super.sendEvent(event)
        default:
            super.sendEvent(event)
        }
    }

    /// 只有「纯背景」算拖动目标：命中视图是内容视图本身，或者它自己声明可拖动。
    /// List / 滚动视图 / 下拉框等真实控件返回 false，保持原有交互。
    private func isBackgroundHit(_ event: NSEvent) -> Bool {
        guard let content = contentView else { return false }
        guard let hit = content.hitTest(event.locationInWindow) else { return false }
        return hit === content || hit.mouseDownCanMoveWindow
    }
}

/// 浮窗位置/大小记忆：首次居中偏上，之后沿用上次位置（屏幕变化导致看不见时兜底回中）
enum PanelPlacement {
    static func restore(key: String, fallbackSize: NSSize, minSize: NSSize, topFraction: CGFloat = 0.25) -> NSRect {
        if let saved = UserDefaults.standard.string(forKey: key) {
            var rect = NSRectFromString(saved)
            if rect.width < minSize.width || rect.height < minSize.height {
                rect.size = fallbackSize
            }
            if NSScreen.screens.contains(where: { $0.visibleFrame.intersects(rect) }) {
                return rect
            }
        }
        guard let screen = NSScreen.main ?? NSScreen.screens.first else {
            return NSRect(origin: .zero, size: fallbackSize)
        }
        return NSRect(
            x: screen.frame.midX - fallbackSize.width / 2,
            y: screen.visibleFrame.maxY - fallbackSize.height - screen.visibleFrame.height * topFraction,
            width: fallbackSize.width,
            height: fallbackSize.height
        )
    }

    static func save(_ frame: NSRect, key: String) {
        UserDefaults.standard.set(NSStringFromRect(frame), forKey: key)
    }
}

/// 会话同步浮窗（替代原 NSMenu 子菜单）
/// - 独立 NSPanel：勾选 / 取消 / 同步操作期间不消失（解决 NSMenu 点选即收起的体验问题）
/// - 失焦不关：用户切到 IDE 操作也保持面板开启；点底部"取消"或同步完成才关闭
/// - 可拖动、位置记忆；不参与调度中心（transient），避免开 Mission Control 时卡在屏幕中央
final class SessionSyncPanelController: NSObject, NSWindowDelegate {
    private static let frameKey = "codeer.sessionSyncPanel.frame"

    private let panel: NSPanel
    private let model: SessionSyncPanelModel
    private var placed = false

    init(model: SessionSyncPanelModel) {
        self.model = model
        let initialSize = NSSize(width: 520, height: 420)
        self.panel = DraggablePanel(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: [.borderless, .resizable, .nonactivatingPanel, .hudWindow],
            backing: .buffered,
            defer: false
        )
        super.init()
        panel.title = "会话同步"
        panel.isOpaque = false
        panel.backgroundColor = .clear                            // 透明，让 SwiftUI 自己画圆角背景
        panel.hasShadow = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.delegate = self
        panel.minSize = NSSize(width: 420, height: 320)
        // NSHostingView 启用 layer，圆角 + 裁剪，SwiftUI 内部 RoundedRectangle 背景被正确剪到圆角内
        let host = DraggableHostingView(rootView: SessionSyncPanelView(model: model))
        host.wantsLayer = true
        host.layer?.cornerRadius = 10
        host.layer?.masksToBounds = true
        host.layer?.backgroundColor = NSColor(white: 0.97, alpha: 1.0).cgColor
        panel.contentView = host
        model.onClose = { [weak self] in
            self?.panel.orderOut(nil)
        }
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
    }

    // 失焦不关：用户切到 IDE 操作过程中面板仍可见
    func windowDidResignKey(_ notification: Notification) {
        // 不关闭——保留用户勾选状态
    }

    func windowDidMove(_ notification: Notification) {
        PanelPlacement.save(panel.frame, key: Self.frameKey)
    }

    func windowDidResize(_ notification: Notification) {
        PanelPlacement.save(panel.frame, key: Self.frameKey)
    }
}

/// 面板数据模型（ObservableObject，让 SwiftUI 视图随状态变化更新）
final class SessionSyncPanelModel: ObservableObject {
    struct Entry: Identifiable, Hashable {
        let id: String           // conversationId
        let title: String
        let updatedAt: Date
        let userId: String
        let isBusy: Bool
    }

    /// 列表加载状态：只有「明确读到未登录」才显示未登录，读取失败要显示原因
    enum LoadState {
        case loading
        case ready
        case signedOut
        case failed(String)
    }

    @Published var entries: [Entry] = []
    @Published var selection: Set<String> = []
    @Published var loadState: LoadState = .loading
    @Published var currentUid: String? = nil
    @Published var currentNickname: String? = nil
    /// 可选目标账号列表（uid != currentUid）
    @Published var targets: [AccountStore.AccountInfo] = []
    /// 当前选中的目标账号 uid
    @Published var selectedTargetUid: String? = nil
    @Published var syncing: Bool = false
    @Published var statusText: String = "正在加载…"
    var onClose: (() -> Void)?
    /// 同步动作（AppDelegate 注入：把勾选 + 目标账号交给 SessionSync）
    var onSync: ((Set<String>, @escaping (String) -> Void) -> Void)?
    /// 重新加载列表
    var onReload: (() -> Void)?

    /// 当前选中的目标账号
    var selectedTarget: AccountStore.AccountInfo? {
        guard let uid = selectedTargetUid else { return nil }
        return targets.first { $0.uid == uid }
    }

    func sync() {
        guard !selection.isEmpty, let target = selectedTarget else { return }
        syncing = true
        statusText = "正在同步到 \(target.nickname)…"
        onSync?(selection) { [weak self] result in
            DispatchQueue.main.async {
                self?.syncing = false
                self?.statusText = result
                if result.hasPrefix("已") {
                    self?.selection.removeAll()
                    // 同步成功后 1.2s 自动关闭，给用户看结果
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                        self?.onClose?()
                    }
                }
            }
        }
    }

    func cancel() {
        onClose?()
    }

    func reload() {
        onReload?()
    }
}

/// macOS 风格的窗口关闭按钮（左上角红圆 + 悬停叉号）
/// 浅色模式：normal 纯红圆，hover 同色 + 黑色 xmark（系统行为）
struct MacCloseButton: View {
    let action: () -> Void
    @State private var hover = false

    // macOS 系统红（浅色模式）：normal #FF5F57 / hover 同色 + 黑 xmark
    private static let redNormal = Color(red: 1.00, green: 0.37, blue: 0.34)

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(Self.redNormal)
                    .frame(width: 12, height: 12)
                    .overlay(
                        Circle().strokeBorder(Color.black.opacity(0.10), lineWidth: 0.5)
                    )
                if hover {
                    Image(systemName: "xmark")
                        .font(.system(size: 7, weight: .heavy))
                        .foregroundStyle(Color(red: 0.40, green: 0.00, blue: 0.00))
                }
            }
            .frame(width: 18, height: 18)   // 比红圆大一圈，保证点击热区 ≥ 18pt
            .contentShape(Rectangle())      // 空白处也响应 hover
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

/// SwiftUI 面板视图
struct SessionSyncPanelView: View {
    @ObservedObject var model: SessionSyncPanelModel

    // HIG：浅色背景（白底黑字），跟系统 NSMenu 风格统一
    private static let bgDeep    = Color(white: 0.97)            // 主背景（接近白）
    private static let bgRow     = Color.white                    // 列表行
    private static let bgRowSel  = Color.accentColor.opacity(0.18) // 选中行（浅蓝）
    private static let textMain  = Color(white: 0.10)             // 主文字（深黑）
    private static let textSub   = Color(white: 0.40)             // 次级文字（中灰）
    private static let textMuted = Color(white: 0.55)             // 弱化文字（浅灰）
    private static let divider   = Color(white: 0.85)             // 分隔线

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()

    var body: some View {
        VStack(spacing: 0) {
            // 标题栏（HIG：左侧 macOS 红圆关闭按钮 → 标题 → 目标账号 Picker → 状态行）
            HStack(spacing: 8) {
                MacCloseButton {
                    model.onClose?()
                }
                .help("关闭（⌘W）")
                Text("会话同步")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Self.textMain)
                Spacer()
                Text(statusLine)
                    .font(.system(size: 11))
                    .foregroundStyle(Self.textSub)
                if !model.targets.isEmpty {
                    HStack(spacing: 4) {
                        Text("目标：")
                            .font(.system(size: 11))
                            .foregroundStyle(Self.textSub)
                        TargetAccountPicker(
                            targets: model.targets,
                            currentUid: model.currentUid,
                            selectedUid: Binding(
                                get: { model.selectedTargetUid },
                                set: { model.selectedTargetUid = $0 }
                            )
                        )
                        .frame(maxWidth: 160)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 8)
            .background(Self.bgDeep)

            Divider().background(Self.divider)

            // 列表
            if model.entries.isEmpty {
                VStack(spacing: 8) {
                    Text(emptyTitle)
                        .font(.system(size: 13))
                        .foregroundStyle(Self.textSub)
                    Text(model.statusText)
                        .font(.system(size: 11))
                        .foregroundStyle(Self.textMuted)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Self.bgDeep)
            } else {
                List(selection: $model.selection) {
                    ForEach(model.entries) { entry in
                        HStack(spacing: 8) {
                            if entry.userId != model.currentUid {
                                Text("［另］")
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(Self.textMuted)
                            }
                            if entry.isBusy {
                                Text("⏳")
                                    .font(.system(size: 12))
                                    .foregroundStyle(Self.textSub)
                            }
                            Text(entry.title)
                                .font(.system(size: 13))
                                .foregroundStyle(Self.textMain)   // 显式白字，避免默认黑色
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Spacer()
                            Text(Self.dateFormatter.string(from: entry.updatedAt))
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(Self.textMuted)
                        }
                        .padding(.vertical, 4)
                        .tag(entry.id)
                        .listRowBackground(
                            model.selection.contains(entry.id)
                                ? Self.bgRowSel
                                : Self.bgRow
                        )
                        .listRowSeparatorTint(Self.divider)
                    }
                }
                .listStyle(.sidebar)                  // macOS 原生行高 + selection 风格
                .scrollContentBackground(.hidden)     // 隐藏 list 默认白底
                .background(Self.bgDeep)
            }

            Divider().background(Self.divider)

            // 底部按钮栏
            HStack(spacing: 8) {
                Button {
                    model.reload()
                } label: {
                    Text("刷新")
                        .font(.system(size: 12))
                }
                .buttonStyle(.borderless)
                .foregroundStyle(Self.textMain)

                Spacer()

                Text("已选 \(model.selection.count) 条")
                    .font(.system(size: 11))
                    .foregroundStyle(Self.textSub)

                Spacer()

                Button {
                    model.cancel()
                } label: {
                    Text("取消")
                        .font(.system(size: 12))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                }
                .buttonStyle(.bordered)
                .tint(Self.textSub)

                Button {
                    model.sync()
                } label: {
                    HStack(spacing: 4) {
                        if model.syncing {
                            ProgressView().controlSize(.small).scaleEffect(0.7)
                        }
                        Text(model.syncing
                             ? "同步中…"
                             : "同步到 \(model.selectedTarget?.nickname ?? "无目标")")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                }
                .buttonStyle(.borderedProminent)
                .tint(.accentColor)
                .disabled(model.syncing || model.selection.isEmpty || model.selectedTarget == nil)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(Self.bgDeep)
        }
        .frame(minWidth: 420, minHeight: 320)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Self.bgDeep)
        )
        .preferredColorScheme(.light)                 // 强制浅色，跟系统 NSMenu 风格统一
        .background(                                  // 不可见按钮：承接 ⌘W 关闭快捷键
            Button("") { model.onClose?() }
                .keyboardShortcut("w", modifiers: .command)
                .opacity(0)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        )
    }

    private var emptyTitle: String {
        switch model.loadState {
        case .loading: return "正在读取会话…"
        case .signedOut: return "CodeBuddy 当前未登录"
        case .failed: return "读取会话失败"
        case .ready: return "没有会话可同步"
        }
    }

    private var statusLine: String {
        switch model.loadState {
        case .loading:
            return "当前：读取中…"
        case .signedOut:
            return "当前：未登录"
        case .failed(let reason):
            return "当前：读取失败（\(reason.prefix(24))）"
        case .ready:
            let nickname = model.currentNickname ?? "未知账号"
            let uidMark = model.currentUid.map { String($0.prefix(8)) } ?? ""
            return uidMark.isEmpty
                ? "当前：\(nickname)"
                : "当前：\(nickname) (\(uidMark))"
        }
    }
}

/// 目标账号下拉选择器（macOS 系统风格）
/// - 使用 SwiftUI Picker 配 .menu 样式，跟 NSMenu 视觉一致
/// - 选项格式：nickname（uid 前 8 位）
struct TargetAccountPicker: View {
    let targets: [AccountStore.AccountInfo]
    let currentUid: String?
    @Binding var selectedUid: String?

    var body: some View {
        Picker("", selection: $selectedUid) {
            ForEach(targets, id: \.uid) { acc in
                HStack(spacing: 4) {
                    Image(systemName: "person.crop.circle")
                        .font(.system(size: 10))
                    Text("\(acc.nickname) (\(String(acc.uid.prefix(8)))")
                        .lineLimit(1)
                }
                .tag(acc.uid as String?)
            }
        }
        .labelsHidden()
        .pickerStyle(.menu)
        .controlSize(.small)
    }
}
