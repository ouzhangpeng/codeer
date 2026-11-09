import Foundation
import CryptoKit

// MARK: - 超时升级策略

/// 卡出现后没人处理的两级升级：
/// 1. T+5min → 通过 agent-autoloop 中台把提醒推到飞书（同一条只发一次）
/// 2. T+10min → 确认框（运行/跳过/拒绝）自动点「运行」；选项卡/输入类只提醒不代答
enum EscalationPolicy {
    /// 发飞书提醒的等待时长（默认 5 分钟；可用 defaults 改小做联调）
    static var remindAfter: TimeInterval {
        let v = UserDefaults.standard.double(forKey: "codeer.escalate.remindAfter")
        return v > 0 ? v : 5 * 60
    }

    /// 自动处理的等待时长（默认 10 分钟；从卡片出现算起，不是从提醒算起）
    static var actAfter: TimeInterval {
        let v = UserDefaults.standard.double(forKey: "codeer.escalate.actAfter")
        return v > 0 ? v : 10 * 60
    }

    /// 自动点「运行」的重试间隔与次数上限（代点可能因窗口失焦/DOM 变化失败）
    static let retryGap: TimeInterval = 60
    static let maxAttempts = 3

    /// 单张卡这一秒该做什么——纯函数，便于用 --escalate-simulate 验证
    struct Step: Equatable {
        /// 是否该发 5 分钟飞书提醒
        var remind = false
        /// 该对卡片做什么：不动作 / 自动点运行 / 危险告警
        var action: Action = .none
    }

    enum Action: Equatable {
        case none
        case run
        case block
    }

    static func step(
        kind: String,
        age: TimeInterval,
        dangerous: Bool,
        autoRunEnabled: Bool,
        guardOn: Bool,
        attempts: Int,
        sinceLastAttempt: TimeInterval
    ) -> Step {
        var step = Step()
        guard kind == "confirm" || kind == "options" || kind == "background" else { return step }
        step.remind = age >= remindAfter
        guard kind == "confirm", autoRunEnabled, age >= actAfter else { return step }
        if guardOn, dangerous {
            step.action = .block
            return step
        }
        if attempts < maxAttempts, sinceLastAttempt >= retryGap {
            step.action = .run
        }
        return step
    }
}

// MARK: - 危险命令识别（仅「危险命令保护」开关打开时生效）

/// 命中即不自动代点，改为再发一条飞书告警，等用户自己决定。
/// 判断基数是确认框里的整段文本（命令 + 说明），宁可多拦不可少拦。
enum DangerGuard {
    private static let patterns: [String] = [
        "sudo ",
        "rm -rf", "rm -fr", "rm -r -f",
        "mkfs", "dd if=", "> /dev/",
        "git push --force", "git push -f", "git reset --hard", "git clean -fd",
        "drop database", "drop table", "truncate table", "delete from",
        "shutdown", "reboot", "killall", "pkill",
        "chmod -r 777", "chmod 777",
        "| sh", "|sh", "| bash", "|bash", "| zsh", "|zsh",
        ":(){", "> /etc/",
    ]

    static func isDangerous(_ text: String) -> Bool {
        let lowered = text.lowercased()
        return patterns.contains { lowered.contains($0) }
    }
}

// MARK: - 飞书提醒（走本机 agent-autoloop 中台）

/// `POST http://127.0.0.1:3350/v1/tell`，用 config.json 里的 source 密钥：
/// 只发 fyi 通知卡（桌面 + 飞书），不跑 Agent、不花 token，同一个 key 天然幂等。
/// 中台密钥每次启动读一次 `~/.agent-autoloop/config.json`，读不到就静默跳过。
enum FeishuNudge {
    private struct Payload: Encodable {
        let key: String
        let text: String
    }

    private static let endpoint = URL(string: "http://127.0.0.1:3350/v1/tell")!
    private static let keyLock = NSLock()
    private static var cachedSourceKey: String?

    static var sourceKey: String? {
        keyLock.lock()
        defer { keyLock.unlock() }
        if let cachedSourceKey { return cachedSourceKey }
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".agent-autoloop/config.json")
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let source = root["source"] as? [String: Any],
              let key = source["key"] as? String, !key.isEmpty
        else { return nil }
        cachedSourceKey = key
        return key
    }

    /// 幂等键：中台只接受 [a-z0-9._-] 且 ≤64 字符。带上卡片出现时间，
    /// 保证「同一条待办消失后再出现」能重新提醒，而同一轮的重复调用不会发两条。
    static func makeKey(item: PendingItem, suffix: String) -> String {
        let epoch = Int(item.since.timeIntervalSince1970)
        return "codeer-\(shortHash(item.id))-\(epoch)-\(suffix)"
    }

    private static func shortHash(_ text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return String(hex.prefix(16))
    }

    /// 异步发送，不阻塞主循环；失败只记日志
    static func send(key: String, text: String) {
        Task { _ = await deliver(key: key, text: text) }
    }

    /// 发一条通知，返回是否成功（--feishu-test 联调用）
    @discardableResult
    static func deliver(key: String, text: String) async -> Bool {
        guard let token = sourceKey else {
            NSLog("[Codeer] 飞书提醒跳过：读不到 ~/.agent-autoloop/config.json 的 source.key")
            return false
        }
        guard let body = try? JSONEncoder().encode(Payload(key: key, text: String(text.prefix(4000)))) else {
            return false
        }
        for attempt in 1...2 {
            var request = URLRequest(url: endpoint)
            request.httpMethod = "POST"
            request.timeoutInterval = 4
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.httpBody = body
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                if (200..<300).contains(code) {
                    NSLog("[Codeer] 飞书提醒已发送 key=%@", key)
                    return true
                }
                NSLog("[Codeer] 飞书提醒失败 HTTP %d：%@", code, String(data: data, encoding: .utf8) ?? "")
                // 4xx 是请求本身的问题（密钥/字段），重试没意义
                if (400..<500).contains(code) { return false }
            } catch {
                NSLog("[Codeer] 飞书提醒失败（第 %d 次）：%@", attempt, error.localizedDescription)
            }
            if attempt == 1 { try? await Task.sleep(nanoseconds: 1_500_000_000) }
        }
        return false
    }
}

// MARK: - 文案

enum EscalationText {
    private static func clock(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }

    private static func kindName(_ kind: String) -> String {
        switch kind {
        case "confirm": return "确认框"
        case "options": return "选项/问题"
        case "background": return "后台对话"
        default: return "待办"
        }
    }

    /// 飞书卡片标题
    static func askTitle(for item: PendingItem) -> String {
        switch item.kind {
        case "confirm": return "Codeer：确认框等你决定"
        case "options": return "Codeer：等你选择"
        case "background": return "Codeer：后台对话等你处理"
        default: return "Codeer：待处理"
        }
    }

    /// 5 分钟提醒：说清是哪张卡、大概内容、以及接下来会不会被自动处理
    static func reminder(for item: PendingItem, age: TimeInterval) -> String {
        let minutes = max(1, Int(age / 60))
        var lines = ["⏰ Codeer：\(kindName(item.kind))已等待 \(minutes) 分钟"]
        lines.append("项目：\(item.projectName)")
        if !item.summary.isEmpty {
            lines.append("内容：\(String(item.summary.prefix(300)))")
        }
        if item.kind == "confirm" {
            if !CodeerPrefs.autoRunOnTimeout {
                lines.append("自动运行已关闭，需要你手动处理")
            } else if CodeerPrefs.dangerGuard && DangerGuard.isDangerous(item.summary) {
                let at = clock(Date().addingTimeInterval(EscalationPolicy.actAfter - age))
                lines.append("⚠️ 命中危险命令保护，不会自动运行（\(at) 起需你手动处理）")
            } else {
                let at = clock(Date().addingTimeInterval(EscalationPolicy.actAfter - age))
                lines.append("\(at) 仍未处理将自动点「运行」")
            }
        } else {
            lines.append("这类待办不能自动处理，需要你手动选择/输入")
        }
        return lines.joined(separator: "\n")
    }

    /// 10 分钟自动运行回执
    static func autoRan(for item: PendingItem) -> String {
        var lines = ["✅ Codeer：已自动点「运行」"]
        lines.append("项目：\(item.projectName)")
        if !item.summary.isEmpty {
            lines.append("内容：\(String(item.summary.prefix(300)))")
        }
        lines.append("时间：\(clock(Date()))")
        return lines.joined(separator: "\n")
    }

    /// 危险命令保护命中：不代点，改为告警
    static func dangerBlocked(for item: PendingItem) -> String {
        var lines = ["🛑 Codeer：确认框超时，但命中危险命令保护，未自动运行"]
        lines.append("项目：\(item.projectName)")
        if !item.summary.isEmpty {
            lines.append("内容：\(String(item.summary.prefix(300)))")
        }
        lines.append("需要你自己判断（卡还在刘海）")
        return lines.joined(separator: "\n")
    }

    /// 本机桌面通知用的一行文案
    static func shortNotice(for item: PendingItem) -> String {
        let head = "\(kindName(item.kind))超时未处理"
        let tail = item.kind == "confirm" && CodeerPrefs.autoRunOnTimeout ? "，稍后自动运行" : ""
        return "\(head)（\(item.projectName)）\(tail)"
    }
}
