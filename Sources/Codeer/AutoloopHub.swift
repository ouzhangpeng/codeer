import Foundation

/// 和本机 agent-autoloop 中台（127.0.0.1:3350）通信：
/// ① 用 worker 密钥发「ask 卡」→ 飞书里是可点的按钮卡
/// ② 用 owner 密钥订阅 `GET /v1/stream` 事实流 → 收到用户在飞书上的点击（type=answer）
/// ③ 用 owner 密钥 `resolve` 关掉已经在本机处理过的卡，避免飞书里留幽灵按钮
///
/// 密钥全部读 `~/.agent-autoloop/config.json`；规则侧需要一条 elsewhere 任务（见 rules.json）。
final class AutoloopHub {
    struct Keys {
        let source: String
        let worker: String
        let owner: String
    }

    /// elsewhere 里登记的任务名（飞书卡片的线程归属）
    static let taskName = "Codeer 按钮"

    static let shared = AutoloopHub()

    private let base = URL(string: "http://127.0.0.1:3350")!
    private let lock = NSLock()
    private var cardToItem: [Int: String] = [:]
    private var itemToCard: [String: Int] = [:]
    private var streaming = false

    /// 飞书点击回调：(待办 item.id, 选项序号)
    var onAnswer: ((String, Int) -> Void)?

    private lazy var keys: Keys? = Self.loadKeys()

    var isConfigured: Bool { keys != nil }

    private static func loadKeys() -> Keys? {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".agent-autoloop/config.json")
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let source = (root["source"] as? [String: Any])?["key"] as? String,
              let worker = (root["worker"] as? [String: Any])?["key"] as? String,
              let owner = root["owner"] as? String,
              !source.isEmpty, !worker.isEmpty, !owner.isEmpty
        else { return nil }
        return Keys(source: source, worker: worker, owner: owner)
    }

    // MARK: - 发卡

    /// 发一张带按钮的 ask 卡；返回中台卡片编号（失败 nil，调用方回落到纯通知）
    func sendAsk(
        itemId: String,
        key: String,
        title: String,
        text: String,
        options: [String],
        recommend: Int?
    ) async -> Int? {
        guard let keys else { return nil }
        guard (2...5).contains(options.count) else { return nil }
        var ask: [String: Any] = [
            "title": String(title.prefix(200)),
            "text": String(text.prefix(4000)),
            "options": options.map { String($0.prefix(200)) },
            "key": key,
        ]
        if let recommend, options.indices.contains(recommend) { ask["recommend"] = recommend }
        let body: [String: Any] = ["task": Self.taskName, "ask": ask]
        guard let payload = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        guard let json = await post(path: "v1/tell", body: payload, key: keys.worker) else { return nil }
        guard let card = json["card"] as? Int else {
            NSLog("[AutoloopHub] 发 ask 卡失败：%@", String(describing: json))
            return nil
        }
        lock.withLock {
            cardToItem[card] = itemId
            itemToCard[itemId] = card
        }
        NSLog("[AutoloopHub] 已发飞书按钮卡 #%d（%d 个选项，%d 字）", card, options.count, text.count)
        return card
    }

    // MARK: - 关掉已处理的卡

    /// 本机已经处理完的待办：把飞书那张卡结案（飞书里不再有可点的按钮）
    func resolve(itemId: String, reason: String) {
        guard let keys else { return }
        let card: Int? = lock.withLock {
            let id = itemToCard.removeValue(forKey: itemId)
            if let id { cardToItem.removeValue(forKey: id) }
            return id
        }
        guard let card else { return }
        let body: [String: Any] = ["reason": String(reason.prefix(1000))]
        guard let payload = try? JSONSerialization.data(withJSONObject: body) else { return }
        Task {
            _ = await post(path: "v1/cards/\(card)/resolve", body: payload, key: keys.owner)
            NSLog("[AutoloopHub] 已结案飞书卡 #%d：%@", card, reason)
        }
    }

    /// 只断开本地映射（飞书上已经被点过/已结案，不必再 resolve）
    func forget(itemId: String) {
        lock.withLock {
            if let id = itemToCard.removeValue(forKey: itemId) {
                cardToItem.removeValue(forKey: id)
            }
        }
    }

    /// 待办已经消失但还没关卡的，统一结案
    func resolveMissing(live: Set<String>, reason: String) {
        let stale: [String] = lock.withLock { itemToCard.keys.filter { !live.contains($0) } }
        for itemId in stale { resolve(itemId: itemId, reason: reason) }
    }

    // MARK: - 订阅事实流（飞书点击）

    func startStreaming() {
        let already: Bool = lock.withLock {
            if streaming { return true }
            streaming = true
            return false
        }
        guard !already, isConfigured else { return }
        Task { [weak self] in
            while true {
                await self?.streamOnce()
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
    }

    private func streamOnce() async {
        guard let keys else { return }
        var request = URLRequest(url: base.appendingPathComponent("v1/stream"))
        request.setValue("Bearer \(keys.owner)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 3600
        let session = URLSession(configuration: {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 3600
            config.timeoutIntervalForResource = 86_400
            return config
        }())
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                NSLog("[AutoloopHub] 事实流连接失败（HTTP %d）",
                      (response as? HTTPURLResponse)?.statusCode ?? -1)
                return
            }
            NSLog("[AutoloopHub] 已订阅中台事实流，等飞书点击")
            for try await line in bytes.lines {
                guard line.hasPrefix("data:") else { continue }
                let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                handleFact(payload)
            }
            NSLog("[AutoloopHub] 事实流结束，3 秒后重连")
        } catch {
            NSLog("[AutoloopHub] 事实流断开：%@", error.localizedDescription)
        }
    }

    /// 只看「卡片被答复」这一条事实：changes 里带 cards 行（state=decided + choice）
    private func handleFact(_ json: String) {
        guard let data = json.data(using: .utf8),
              let fact = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (fact["type"] as? String) == "answer",
              let changes = fact["changes"] as? [[String: Any]]
        else { return }
        for change in changes where (change["table"] as? String) == "cards" {
            guard let row = change["row"] as? [String: Any],
                  (row["state"] as? String) == "decided",
                  let choice = row["choice"] as? Int
            else { continue }
            let rawKey = change["key"] as? String ?? ""
            guard let card = Int(rawKey) ?? (row["id"] as? Int) else { continue }
            let itemId: String? = lock.withLock {
                let id = cardToItem.removeValue(forKey: card)
                if let id { itemToCard.removeValue(forKey: id) }
                return id
            }
            guard let itemId else { continue }
            NSLog("[AutoloopHub] 飞书点击卡 #%d → 选项 %d（待办 %@）", card, choice, String(itemId.prefix(40)))
            onAnswer?(itemId, choice)
        }
    }

    // MARK: - HTTP

    private func post(path: String, body: Data, key: String) async -> [String: Any]? {
        var request = URLRequest(url: base.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.timeoutInterval = 5
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.httpBody = body
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            if !(200..<300).contains(code) {
                NSLog("[AutoloopHub] %@ 失败 HTTP %d：%@", path, code, String(data: data, encoding: .utf8) ?? "")
                return nil
            }
            return json
        } catch {
            NSLog("[AutoloopHub] %@ 失败：%@", path, error.localizedDescription)
            return nil
        }
    }
}
