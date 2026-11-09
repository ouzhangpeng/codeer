import Foundation
import CryptoKit

/// 直接调用本机 `lark-cli` 完成飞书侧的一切，不再经过 agent-autoloop 中台：
/// ① 发纯文字提醒（`im +messages-send --text`，带幂等键）
/// ② 发可点的按钮卡（`im +messages-send --msg-type interactive`）
/// ③ 收点击（常驻 `event consume card.action.trigger`，一行一个 JSON）
/// ④ 把已处理的卡改成结案样式（`im messages patch`）
///
/// 身份：`lark-cli auth status` 里本人 open_id + bot 身份；两个客户端凭据由 lark-cli 自己管，
/// Codeer 不碰 app secret。只有本机的 lark-cli 在跑，点击回调不会和别人抢。
final class FeishuBridge {
    struct Settings {
        let binary: String
        let openId: String
    }

    struct RunResult {
        let code: Int32
        let stdout: String
        let stderr: String
        var ok: Bool { code == 0 }
    }

    static let shared = FeishuBridge()

    /// 飞书点击回调：(待办 item.id, 选项序号)
    var onAnswer: ((String, Int) -> Void)?

    private let lock = NSLock()
    private var cachedSettings: Settings?
    private var resolvedOnce = false
    private var listening = false
    private var listener: Process?

    /// 回调 token（短哈希）→ 待办 id
    private var tokenToItem: [String: String] = [:]
    /// message_id → 待办 id
    private var messageToItem: [String: String] = [:]
    /// 待办 id → message_id
    private var itemToMessage: [String: String] = [:]
    /// 发出去的卡原样留一份，处理后拿它重建「问题 + 你的选择」，按钮撤掉但内容不丢
    private struct SentCard {
        let title: String
        let text: String
        let options: [String]
        let sentAt: Date
    }
    private var sentCards: [String: SentCard] = [:]

    /// 能不能用（找不到 lark-cli 或取不到 open_id 就是不能用）。会阻塞一次解析，别在主线程首次调用。
    var isConfigured: Bool { settings() != nil }

    // MARK: - 配置解析

    private func settings() -> Settings? {
        lock.lock()
        if resolvedOnce {
            let value = cachedSettings
            lock.unlock()
            return value
        }
        lock.unlock()

        let found = Self.resolve()
        lock.lock()
        resolvedOnce = true
        cachedSettings = found
        lock.unlock()
        if found == nil {
            NSLog("[FeishuBridge] 不可用：找不到 lark-cli 或取不到本人 open_id")
        }
        return found
    }

    private static func resolve() -> Settings? {
        let env = ProcessInfo.processInfo.environment
        guard let binary = env["CODEER_LARK_CLI"].flatMap({ FileManager.default.isExecutableFile(atPath: $0) ? $0 : nil })
            ?? findLarkCLI()
        else { return nil }
        let openId = env["CODEER_FEISHU_OPEN_ID"] ?? fetchOpenId(binary: binary)
        guard let openId, !openId.isEmpty else { return nil }
        NSLog("[FeishuBridge] 使用 %@，本人 %@", binary, openId)
        return Settings(binary: binary, openId: openId)
    }

    /// App 从 Finder 启动时 PATH 很短，先按常见安装位置找，最后才问登录 shell。
    private static func findLarkCLI() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let versions = home.appendingPathComponent(".nvm/versions/node")
        if let names = try? FileManager.default.contentsOfDirectory(atPath: versions.path) {
            let ordered = names.sorted { $0.compare($1, options: .numeric) == .orderedAscending }
            for name in ordered.reversed() {
                let candidate = versions.appendingPathComponent("\(name)/bin/lark-cli").path
                if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
            }
        }
        let fixed = [
            "/opt/homebrew/bin/lark-cli",
            "/usr/local/bin/lark-cli",
            home.appendingPathComponent(".local/bin/lark-cli").path,
        ]
        for candidate in fixed where FileManager.default.isExecutableFile(atPath: candidate) { return candidate }

        let printed = runProcess("/bin/zsh", ["-lc", "command -v lark-cli"], input: nil, timeout: 15).stdout
        let path = printed.trimmingCharacters(in: .whitespacesAndNewlines)
        return path.isEmpty ? nil : path
    }

    private static func fetchOpenId(binary: String) -> String? {
        let result = runProcess(binary, ["auth", "status"], input: nil, timeout: 20)
        guard result.ok,
              let data = result.stdout.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let identities = root["identities"] as? [String: Any],
              let user = identities["user"] as? [String: Any],
              let openId = user["openId"] as? String
        else { return nil }
        return openId
    }

    // MARK: - 发纯文字

    func sendText(idempotencyKey: String, text: String) async -> Bool {
        await offMain { [self] in
            guard let settings = settings() else { return false }
            var args = [
                "im", "+messages-send",
                "--user-id", settings.openId,
                "--as", "bot",
                "--text", String(text.prefix(4000)),
            ]
            let key = Self.sanitizedKey(idempotencyKey)
            if !key.isEmpty { args += ["--idempotency-key", key] }
            let result = Self.runProcess(settings.binary, args, input: nil, timeout: 30)
            if result.ok {
                NSLog("[FeishuBridge] 文字提醒已发送 key=%@", key)
                return true
            }
            NSLog("[FeishuBridge] 文字提醒失败：%@", result.stderr.isEmpty ? result.stdout : result.stderr)
            return false
        }
    }

    // MARK: - 发按钮卡

    /// 发一张带按钮的卡；返回 message_id（失败 nil，调用方回落到纯文字通知）
    func sendAsk(
        itemId: String,
        key: String,
        title: String,
        text: String,
        options: [String],
        recommend: Int?
    ) async -> String? {
        guard (2...5).contains(options.count) else { return nil }
        let token = Self.token(for: itemId)
        let card = Self.card(
            title: title,
            text: text,
            options: options,
            recommend: recommend,
            token: token
        )
        return await offMain { [self] in
            guard let settings = settings(),
                  let payload = try? JSONSerialization.data(withJSONObject: card),
                  let json = String(data: payload, encoding: .utf8)
            else { return nil }
            var args = [
                "im", "+messages-send",
                "--user-id", settings.openId,
                "--as", "bot",
                "--msg-type", "interactive",
                "--content", "-",
            ]
            let idempotency = Self.sanitizedKey(key)
            if !idempotency.isEmpty { args += ["--idempotency-key", idempotency] }
            let result = Self.runProcess(settings.binary, args, input: json, timeout: 30)
            guard result.ok,
                  let data = result.stdout.data(using: .utf8),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let messageId = ((root["data"] as? [String: Any])?["message_id"] as? String) ?? (root["message_id"] as? String)
            else {
                NSLog("[FeishuBridge] 发按钮卡失败：%@",
                      result.ok ? result.stdout : (result.stderr.isEmpty ? result.stdout : result.stderr))
                return nil
            }
            lock.withLock {
                tokenToItem[token] = itemId
                messageToItem[messageId] = itemId
                itemToMessage[itemId] = messageId
                sentCards[messageId] = SentCard(title: title, text: text, options: options, sentAt: Date())
            }
            NSLog("[FeishuBridge] 已发按钮卡 %@（%d 个选项）", messageId, options.count)
            return messageId
        }
    }

    // MARK: - 结案

    /// 本机已经处理完的待办：把飞书那张卡改成「已处理」，按钮消失
    func resolve(itemId: String, reason: String) {
        var messageId: String?
        var original: SentCard?
        lock.withLock {
            messageId = itemToMessage.removeValue(forKey: itemId)
            if let id = messageId {
                messageToItem.removeValue(forKey: id)
                tokenToItem = tokenToItem.filter { $0.value != itemId }
                original = sentCards.removeValue(forKey: id)
            }
        }
        guard let messageId else { return }
        Task.detached { [self] in
            await settle(messageId: messageId, outcome: "已在本机处理，不用你再决定了", note: reason, original: original, chosen: nil)
        }
        NSLog("[FeishuBridge] 已结案飞书卡 %@：%@", messageId, reason)
    }

    /// 只断开本地映射（飞书上已经被点过/已结案，不必再改卡）
    func forget(itemId: String) {
        lock.withLock {
            if let id = itemToMessage.removeValue(forKey: itemId) {
                messageToItem.removeValue(forKey: id)
                tokenToItem = tokenToItem.filter { $0.value != itemId }
                sentCards.removeValue(forKey: id)
            }
        }
    }

    /// 待办已经消失但还没关卡的，统一结案
    func resolveMissing(live: Set<String>, reason: String) {
        let stale: [String] = lock.withLock { itemToMessage.keys.filter { !live.contains($0) } }
        for itemId in stale { resolve(itemId: itemId, reason: reason) }
    }

    /// 改卡：保留原来的问题和选项，把按钮换成「你的选择」，方便事后回看当时在决定什么
    private func settle(messageId: String, outcome: String, note: String, original: SentCard?, chosen: Int?) async {
        let card = Self.settledCard(original: original, outcome: outcome, note: note, chosen: chosen)
        await offMain { [self] in
            guard let settings = settings(),
                  let payload = try? JSONSerialization.data(withJSONObject: card),
                  let json = String(data: payload, encoding: .utf8),
                  let body = try? JSONSerialization.data(withJSONObject: ["content": json])
            else { return }
            let result = Self.runProcess(
                settings.binary,
                ["im", "messages", "patch", "--message-id", messageId, "--as", "bot", "--data", "-"],
                input: String(data: body, encoding: .utf8),
                timeout: 30
            )
            if !result.ok {
                NSLog("[FeishuBridge] 改卡失败 %@：%@", messageId,
                      result.stderr.isEmpty ? result.stdout : result.stderr)
            }
        }
    }

    // MARK: - 收点击

    func startListening() {
        let already: Bool = lock.withLock {
            if listening { return true }
            listening = true
            return false
        }
        guard !already else { return }
        Task.detached(priority: .utility) { [self] in
            while true {
                guard let settings = settings() else {
                    NSLog("[FeishuBridge] 没有可用配置，点击监听不启动")
                    return
                }
                listenOnce(settings: settings)
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }

    private func listenOnce(settings: Settings) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: settings.binary)
        process.arguments = ["event", "consume", "card.action.trigger", "--as", "bot"]
        process.environment = Self.environment(binary: settings.binary)

        let out = Pipe()
        let err = Pipe()
        // stdin 保持打开：lark-cli 在 stdin 关闭时会结束这个无界消费
        let input = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = input

        do {
            try process.run()
        } catch {
            NSLog("[FeishuBridge] 点击监听启动失败：%@", error.localizedDescription)
            return
        }
        listener = process
        NSLog("[FeishuBridge] 已开始监听飞书卡片点击（pid %d）", process.processIdentifier)

        var buffer = Data()
        out.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else { return }
            buffer.append(chunk)
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[buffer.startIndex..<newline])
                buffer = Data(buffer[buffer.index(after: newline)...])
                guard !line.isEmpty, let text = String(data: line, encoding: .utf8) else { continue }
                self?.handleEvent(text)
            }
        }
        err.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty, let text = String(data: chunk, encoding: .utf8) else { return }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { NSLog("[FeishuBridge] lark-cli: %@", trimmed) }
        }

        process.waitUntilExit()
        out.fileHandleForReading.readabilityHandler = nil
        err.fileHandleForReading.readabilityHandler = nil
        listener = nil
        NSLog("[FeishuBridge] 点击监听退出（code %d），5 秒后重连", process.terminationStatus)
    }

    /// 一行一个卡片的事件：只认本人点的、带 token 的按钮
    private func handleEvent(_ line: String) {
        guard let settings = settings(),
              let data = line.data(using: .utf8),
              let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return }

        if let operatorId = event["operator_id"] as? String, operatorId != settings.openId {
            NSLog("[FeishuBridge] 忽略非本人点击：%@", operatorId)
            return
        }
        let value: [String: Any]? = {
            if let text = event["action_value"] as? String {
                return (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
            }
            return event["action_value"] as? [String: Any]
        }()
        guard let value,
              let token = value["token"] as? String,
              let choice = value["choice"] as? Int
        else { return }

        let messageId = event["message_id"] as? String
        var itemId: String?
        var original: SentCard?
        lock.withLock {
            itemId = tokenToItem.removeValue(forKey: token)
            if let id = itemId {
                itemToMessage.removeValue(forKey: id)
                if let messageId {
                    messageToItem.removeValue(forKey: messageId)
                    original = sentCards.removeValue(forKey: messageId)
                }
            }
        }
        guard let itemId else {
            NSLog("[FeishuBridge] 点击的卡已失效，忽略")
            return
        }
        NSLog("[FeishuBridge] 飞书点击 → 选项 %d（待办 %@）", choice, String(itemId.prefix(40)))
        onAnswer?(itemId, choice)
        if let messageId {
            let label = original?.options.indices.contains(choice) == true ? original!.options[choice] : "第 \(choice + 1) 项"
            Task.detached { [self] in
                await settle(messageId: messageId, outcome: "你选择了「\(label)」", note: "", original: original, chosen: choice)
            }
        }
    }

    // MARK: - 卡片结构

    /// 处理后的卡：标题和原文照旧、勾出你点的那一项、按钮全部撤掉
    private static func settledCard(original: SentCard?, outcome: String, note: String, chosen: Int?) -> [String: Any] {
        let title = original?.title ?? "Codeer：已处理"
        var elements: [[String: Any]] = []
        if let text = original?.text, !text.isEmpty {
            elements.append(["tag": "markdown", "content": String(text.prefix(4000))])
        }
        elements.append(["tag": "markdown", "content": "**\(outcome)**"])
        if let options = original?.options {
            for (index, label) in options.enumerated() {
                let mine = index == chosen
                elements.append([
                    "tag": "div",
                    "text": [
                        "tag": "plain_text",
                        "content": mine ? "✓ \(label)（你的选择）" : "    \(label)",
                    ],
                ])
            }
        }
        if !note.isEmpty {
            elements.append(["tag": "div", "text": ["tag": "plain_text", "content": String(note.prefix(500))]])
        }
        return [
            "schema": "2.0",
            "config": ["update_multi": true, "enable_forward": false],
            "header": [
                "title": ["tag": "plain_text", "content": String(title.prefix(200))],
                "template": "grey",
            ],
            "body": ["elements": elements],
        ]
    }

    private static func card(
        title: String,
        text: String,
        options: [String],
        recommend: Int?,
        token: String?,
        settled: Bool = false
    ) -> [String: Any] {
        var elements: [[String: Any]] = []
        if !text.isEmpty {
            elements.append(["tag": "markdown", "content": String(text.prefix(4000))])
        }
        if let token {
            for (index, label) in options.enumerated() {
                elements.append([
                    "tag": "interactive_container",
                    "width": "fill",
                    "has_border": true,
                    "border_color": index == recommend ? "blue" : "grey",
                    "corner_radius": "8px",
                    "padding": "8px 12px 8px 12px",
                    "behaviors": [[
                        "type": "callback",
                        "value": ["token": token, "choice": index],
                    ]],
                    "elements": [[
                        "tag": "div",
                        "text": ["tag": "plain_text", "content": String(label.prefix(200))],
                    ]],
                ])
            }
        }
        return [
            "schema": "2.0",
            "config": ["update_multi": true, "enable_forward": false],
            "header": [
                "title": ["tag": "plain_text", "content": String(title.prefix(200))],
                "template": settled ? "grey" : "blue",
            ],
            "body": ["elements": elements],
        ]
    }

    // MARK: - 小工具

    /// 回调里带的短 token：固定长度、可放 JSON，映射回真正的 item.id
    private static func token(for itemId: String) -> String {
        let digest = SHA256.hash(data: Data(itemId.utf8))
        return digest.map { String(format: "%02x", $0) }.joined().prefix(16).description
    }

    /// lark-cli 的幂等键上限 50 字符
    private static func sanitizedKey(_ raw: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789._-")
        let cleaned = raw.lowercased().map { allowed.contains($0) ? $0 : "-" }
        return String(String(cleaned).prefix(50))
    }

    private static func environment(binary: String) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let directory = (binary as NSString).deletingLastPathComponent
        let base = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        env["PATH"] = "\(directory):\(base)"
        return env
    }

    private func offMain<T>(_ work: @escaping () -> T) async -> T {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: work())
            }
        }
    }

    /// 同步跑一个短命令，超时就 terminate（输出都很小，顺序读两个管道够用）
    private static func runProcess(
        _ executable: String,
        _ arguments: [String],
        input: String?,
        timeout: TimeInterval
    ) -> RunResult {
        runProcess(executable, arguments, input: input, timeout: timeout, environment: nil)
    }

    private static func runProcess(
        _ executable: String,
        _ arguments: [String],
        input: String?,
        timeout: TimeInterval,
        environment: [String: String]?
    ) -> RunResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = environment ?? Self.environment(binary: executable)

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        do {
            try process.run()
        } catch {
            return RunResult(code: -1, stdout: "", stderr: error.localizedDescription)
        }
        if let input, let data = input.data(using: .utf8) {
            stdinPipe.fileHandleForWriting.write(data)
        }
        stdinPipe.fileHandleForWriting.closeFile()

        let watchdog = DispatchWorkItem {
            if process.isRunning { process.terminate() }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)

        let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        watchdog.cancel()

        return RunResult(
            code: process.terminationStatus,
            stdout: String(data: stdoutData, encoding: .utf8) ?? "",
            stderr: String(data: stderrData, encoding: .utf8) ?? ""
        )
    }
}
