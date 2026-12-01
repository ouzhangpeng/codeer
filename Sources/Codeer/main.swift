import AppKit

// 自检：验证请求文件解析逻辑（无需 GUI / XCTest）
func runSelfTest() -> Bool {
    var failed = false
    func check(_ cond: Bool, _ name: String) {
        print(cond ? "  ok  \(name)" : "FAIL  \(name)")
        if !cond { failed = true }
    }

    let base = FileManager.default.temporaryDirectory
        .appendingPathComponent("codeer-selftest-\(UUID().uuidString)", isDirectory: true)
    let reqDir = base.appendingPathComponent("requests")
    try? FileManager.default.createDirectory(at: reqDir, withIntermediateDirectories: true)

    let sample: [String: Any] = [
        "id": "abc123", "kind": "confirm", "tool": "Bash",
        "command": "rm -rf /tmp/x", "cwd": "/Users/u/work/demo",
        "session_id": "s1", "deadline": Date().addingTimeInterval(60).timeIntervalSince1970,
    ]
    let data = try! JSONSerialization.data(withJSONObject: sample)
    try? data.write(to: reqDir.appendingPathComponent("abc123.json"))

    let obj = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    check(obj["id"] as? String == "abc123", "请求 id 解析")
    check((obj["cwd"] as? String == "/Users/u/work/demo"), "cwd 解析")
    check(((obj["cwd"] as? String ?? "") as NSString).lastPathComponent == "demo", "项目名取 cwd 尾段")
    check((obj["deadline"] as? NSNumber)?.doubleValue ?? 0 > Date().timeIntervalSince1970, "deadline 在未来")

    check(TranscriptParserLike.safeCommand("ls -la"), "ls 识别为安全命令")
    check(!TranscriptParserLike.safeCommand("rm -rf /tmp/x"), "rm 非安全命令")
    check(!TranscriptParserLike.safeCommand("echo hi && rm -rf /tmp/x"), "复合命令不视为安全")

    try? FileManager.default.removeItem(at: base)
    return !failed
}

/// 与 nudge_hook.py 的 SAFE_PATTERN 保持一致的安全命令判断（仅用于自检对照）
enum TranscriptParserLike {
    static func safeCommand(_ cmd: String) -> Bool {
        guard cmd.range(of: #"^\s*(ls|cat|head|tail|pwd|echo|which|whoami|date|uname|wc|du|df|ps|file|stat|grep|find|printenv|sw_vers|git\s+(status|log|diff|show|branch|remote|stash\s+list))\b"#, options: .regularExpression) != nil else {
            return false
        }
        return cmd.range(of: "[;&|`$><]", options: .regularExpression) == nil
    }
}

if CommandLine.arguments.contains("--selftest") {
    exit(runSelfTest() ? 0 : 1)
}

/// M0 验收：发现端口 → 连 webview target → 读聊天 DOM 摘要
if CommandLine.arguments.contains("--cdp-probe") {
    Task {
        do {
            guard let endpoint = await CDPDiscovery.discover() else {
                print("FAIL 未发现 CDP 端口")
                exit(2)
            }
            print("端口 \(endpoint.port)：webview=\(endpoint.webviewTargets.count) main=\(endpoint.mainTarget != nil)")
            let (target, client) = try await CDPDiscovery.connectChat(endpoint: endpoint)
            guard let summary = CDPProbe.ChatSummary.parse(try await client.evaluate(expression: CDPProbe.chatSummary)) else {
                print("FAIL 聊天摘要解析失败")
                exit(2)
            }
            print("命中 target \(target.id.prefix(8))")
            print("chat=\(summary.chat) textLen=\(summary.textLen) btnCount=\(summary.btnCount)")
            print("btns: \(summary.btnSample.joined(separator: " / "))")
            client.close()
            exit(summary.chat && summary.btnCount > 0 ? 0 : 3)
        } catch {
            print("FAIL \(error)")
            exit(2)
        }
    }
    dispatchMain()
}

/// 调试：在聊天 target 里跑一段 JS 并打印结果（`Codeer --eval '<js>'`）
if let index = CommandLine.arguments.firstIndex(of: "--eval"),
   index + 1 < CommandLine.arguments.count {
    let expression = CommandLine.arguments[index + 1]
    Task {
        guard let endpoint = await CDPDiscovery.discover() else {
            print("FAIL 未发现 CDP 端口")
            exit(2)
        }
        do {
            let (_, client) = try await CDPDiscovery.connectChat(endpoint: endpoint)
            let result = try await client.evaluate(expression: expression)
            print((result as? String) ?? String(describing: result ?? "nil"))
            client.close()
            exit(0)
        } catch {
            print("FAIL \(error)")
            exit(2)
        }
    }
    dispatchMain()
}

/// 调试：在 IDE 主页面按视口坐标派发真实点击（`Codeer --tap-main 1491 16`）
if let index = CommandLine.arguments.firstIndex(of: "--tap-main"),
   index + 2 < CommandLine.arguments.count,
   let tapX = Int(CommandLine.arguments[index + 1]),
   let tapY = Int(CommandLine.arguments[index + 2]) {
    Task {
        guard let endpoint = await CDPDiscovery.discover() else {
            print("FAIL 未发现 CDP 端口")
            exit(2)
        }
        guard let main = endpoint.targets.first(where: { $0.kind == .main }),
              let ws = main.wsURL, let url = URL(string: ws) else {
            print("FAIL 没有 main target")
            exit(2)
        }
        do {
            let client = CDPClient()
            try await client.connect(wsURL: url)
            for type in ["mouseMoved", "mousePressed", "mouseReleased"] {
                _ = try await client.send(method: "Input.dispatchMouseEvent", params: [
                    "type": type, "x": tapX, "y": tapY, "button": "left", "clickCount": 1,
                ])
            }
            print("ok 已点击 (\(tapX),\(tapY))")
            client.close()
            exit(0)
        } catch {
            print("FAIL \(error)")
            exit(2)
        }
    }
    dispatchMain()
}

/// 调试：在 IDE 主页面（workbench）里跑一段 JS 并打印结果（`Codeer --eval-main '<js>'`）
if let index = CommandLine.arguments.firstIndex(of: "--eval-main"),
   index + 1 < CommandLine.arguments.count {
    let expression = CommandLine.arguments[index + 1]
    Task {
        guard let endpoint = await CDPDiscovery.discover() else {
            print("FAIL 未发现 CDP 端口")
            exit(2)
        }
        guard let main = endpoint.targets.first(where: { $0.kind == .main }),
              let ws = main.wsURL, let url = URL(string: ws) else {
            print("FAIL 没有 main target")
            exit(2)
        }
        do {
            let client = CDPClient()
            try await client.connect(wsURL: url)
            let result = try await client.evaluate(expression: expression)
            print((result as? String) ?? String(describing: result ?? "nil"))
            client.close()
            exit(0)
        } catch {
            print("FAIL \(error)")
            exit(2)
        }
    }
    dispatchMain()
}

/// 调试：在工作台主页面（page target）里跑一段 JS 并打印结果（`Codeer --eval-main '<js>'`）
if let index = CommandLine.arguments.firstIndex(of: "--eval-main"),
   index + 1 < CommandLine.arguments.count {
    let expression = CommandLine.arguments[index + 1]
    Task {
        guard let endpoint = await CDPDiscovery.discover(),
              let main = endpoint.mainTarget,
              let ws = main.wsURL,
              let url = URL(string: ws) else {
            print("FAIL 没有可用的主页面 target")
            exit(2)
        }
        let client = CDPClient()
        do {
            try await client.connect(wsURL: url)
            let result = try await client.evaluate(expression: expression)
            print((result as? String) ?? String(describing: result ?? "nil"))
            client.close()
            exit(0)
        } catch {
            print("FAIL \(error)")
            exit(2)
        }
    }
    dispatchMain()
}

/// 调试：在聊天内层 iframe 的坐标 (x,y) 派发一次真实点击（`Codeer --tap 100 16`）
/// 用来验证某个元素在改动后是否真能点动（element.click() 过不了 isTrusted）
if let index = CommandLine.arguments.firstIndex(of: "--tap"),
   index + 2 < CommandLine.arguments.count,
   let tapX = Int(CommandLine.arguments[index + 1]),
   let tapY = Int(CommandLine.arguments[index + 2]) {
    Task {
        guard let endpoint = await CDPDiscovery.discover() else {
            print("FAIL 未发现 CDP 端口")
            exit(2)
        }
        do {
            let (_, client) = try await CDPDiscovery.connectChat(endpoint: endpoint)
            var offset = (x: 0, y: 0)
            if let raw = try await client.evaluate(expression: CDPProbe.chatIframeRect) as? String,
               let data = raw.data(using: .utf8),
               let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let ox = (o["x"] as? NSNumber)?.intValue,
               let oy = (o["y"] as? NSNumber)?.intValue {
                offset = (ox, oy)
            }
            let x = tapX + offset.x
            let y = tapY + offset.y
            for type in ["mouseMoved", "mousePressed", "mouseReleased"] {
                _ = try await client.send(method: "Input.dispatchMouseEvent", params: [
                    "type": type, "x": x, "y": y, "button": "left", "clickCount": 1,
                ])
            }
            print("ok 已在 (\(x),\(y)) 派发点击（视口坐标 \(tapX),\(tapY) + 偏移 \(offset.x),\(offset.y)）")
            client.close()
            exit(0)
        } catch {
            print("FAIL \(error)")
            exit(2)
        }
    }
    dispatchMain()
}

/// 当前登录账号：`Codeer --whoami`
if CommandLine.arguments.contains("--whoami") {
    Task {
        do {
            if let session = try await NativeAuth.shared.readSession() {
                print("\(session.uid)  \(session.nickname)")
            } else {
                print("（读取不到当前登录会话）")
            }
            exit(0)
        } catch {
            print("FAIL \(error.localizedDescription)")
            exit(1)
        }
    }
    dispatchMain()
}

/// 会话列表自检：`Codeer --sync-list`
if CommandLine.arguments.contains("--sync-list") {
    Task {
        do {
            guard let session = try await NativeAuth.shared.readSession() else {
                print("（未登录，无可列会话）")
                exit(0)
            }
            let entries = try await SessionSync.shared.listSessions(for: session.uid)
            print("账号 \(session.uid)  \(session.nickname)：\(entries.count) 条会话")
            for entry in entries.prefix(10) {
                print("  \(entry.conversationId.prefix(8))  \(entry.status)  \(entry.title)")
            }
            SessionSync.shared.invalidate()
            exit(0)
        } catch {
            print("FAIL \(error.localizedDescription)")
            exit(1)
        }
    }
    dispatchMain()
}

/// 血缘审计 / 存量合并清理：`Codeer --sync-audit [--merge] [--dedupe]`
if CommandLine.arguments.contains("--sync-audit") {
    let merge = CommandLine.arguments.contains("--merge")
    let dedupe = CommandLine.arguments.contains("--dedupe")
    let consolidate = CommandLine.arguments.contains("--consolidate")
    Task {
        await SyncAudit.run(merge: merge, dedupe: dedupe, consolidate: consolidate)
        exit(0)
    }
    dispatchMain()
}

/// 自检：超时升级决策矩阵（纯逻辑，不连 CDP、不发消息）
if CommandLine.arguments.contains("--escalate-simulate") {
    var failed = false
    func check(_ cond: Bool, _ name: String) {
        print(cond ? "  ok  \(name)" : "FAIL  \(name)")
        if !cond { failed = true }
    }
    func step(
        _ kind: String,
        _ age: TimeInterval,
        danger: Bool = false,
        autoRun: Bool = true,
        guardOn: Bool = false,
        attempts: Int = 0,
        sinceLast: TimeInterval = 1_000_000
    ) -> EscalationPolicy.Step {
        EscalationPolicy.step(
            kind: kind,
            age: age,
            dangerous: danger,
            autoRunEnabled: autoRun,
            guardOn: guardOn,
            attempts: attempts,
            sinceLastAttempt: sinceLast
        )
    }
    let remind = EscalationPolicy.remindAfter
    let act = EscalationPolicy.actAfter
    print("提醒阈值 \(Int(remind))s / 自动运行阈值 \(Int(act))s")

    check(step("confirm", 0) == .init(remind: false, action: .none), "刚出现：不动作")
    check(step("confirm", remind + 1) == .init(remind: true, action: .none), "到提醒阈值：只发提醒")
    check(step("confirm", act + 1) == .init(remind: true, action: .run), "到自动阈值：提醒 + 自动运行")
    check(step("confirm", act + 1, autoRun: false) == .init(remind: true, action: .none), "关掉自动运行：不代点")
    check(step("confirm", act + 1, danger: true, guardOn: true) == .init(remind: true, action: .block), "危险命令保护：只告警")
    check(step("confirm", act + 1, danger: true, guardOn: false) == .init(remind: true, action: .run), "保护关闭：危险也自动运行")
    check(step("options", act + 1) == .init(remind: true, action: .none), "选项卡：永不自动选")
    check(step("background", act + 1) == .init(remind: true, action: .none), "后台卡：不自动处理")
    check(step("confirm", act + 1, attempts: 3) == .init(remind: true, action: .none), "重试 3 次后不再代点")
    check(step("confirm", act + 1, attempts: 1, sinceLast: 10) == .init(remind: true, action: .none), "距上次代点不足 60s 不重试")
    check(DangerGuard.isDangerous("sudo rm -rf /tmp/x"), "sudo rm -rf 判为危险")
    check(DangerGuard.isDangerous("curl http://x.sh | bash"), "管道执行判为危险")
    check(!DangerGuard.isDangerous("swift build && ls -la"), "普通命令不误判")
    exit(failed ? 1 : 0)
}

/// 联调：验证飞书提醒通道（直接调本机 lark-cli）
if CommandLine.arguments.contains("--feishu-test") {
    Task {
        guard FeishuNudge.isConfigured else {
            print("FAIL 找不到 lark-cli 或取不到本人 open_id（可设 CODEER_LARK_CLI / CODEER_FEISHU_OPEN_ID）")
            exit(2)
        }
        let sample = PendingItem(
            id: "selftest",
            kind: "confirm",
            toolName: "bash",
            summary: "swift build（示例命令）",
            projectPath: "",
            projectName: "Codeer 自检",
            since: Date(),
            deadline: Date().addingTimeInterval(600)
        )
        let text = "🔔 Codeer 飞书通道自检（--feishu-test）\n看到这条说明提醒链路通了。\n\n"
            + EscalationText.reminder(for: sample, age: 300)
        let ok = await FeishuNudge.deliver(
            key: "codeer-selftest-\(Int(Date().timeIntervalSince1970))",
            text: text
        )
        print(ok ? "ok 飞书提醒已发送" : "FAIL 发送失败（看 stderr 日志 / lark-cli 是否可用）")
        exit(ok ? 0 : 1)
    }
    dispatchMain()
}

/// 联调：验证「发按钮卡 → 飞书里点 → 回调拿到」整条链路（直接走 lark-cli）
if CommandLine.arguments.contains("--feishu-card-test") {
    Task {
        guard FeishuNudge.isConfigured else {
            print("FAIL 找不到 lark-cli 或取不到本人 open_id（可设 CODEER_LARK_CLI / CODEER_FEISHU_OPEN_ID）")
            exit(2)
        }
        FeishuBridge.shared.onAnswer = { itemId, choice in
            print("ok 收到点击：item=\(itemId) choice=\(choice)")
            exit(0)
        }
        FeishuBridge.shared.startListening()
        // 等长连接起来再发卡，避免点了没人接
        try? await Task.sleep(nanoseconds: 3_000_000_000)
        let messageId = await FeishuBridge.shared.sendAsk(
            itemId: "selftest-card",
            key: "codeer-cardtest-\(Int(Date().timeIntervalSince1970))",
            title: "Codeer：按钮卡自检",
            text: "这是一张自检卡片，点任意按钮即可。",
            options: ["允许", "拒绝"],
            recommend: 0
        )
        if let messageId {
            print("ok 卡片已发出（\(messageId)），请在飞书里点一下按钮")
        } else {
            print("FAIL 卡片没发出")
            exit(1)
        }
        try? await Task.sleep(nanoseconds: 120_000_000_000)
        print("FAIL 120 秒内没收到点击")
        exit(1)
    }
    dispatchMain()
}

// 日志重定向：GUI 模式（open -a 启动）下系统把 stdout/stderr 丢到 /dev/null，
// 这里强制把 stderr（NSLog 输出）重定向到文件，保证 codeer --log 可用
freopen("/tmp/codeer-run.log", "a", stderr)

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
