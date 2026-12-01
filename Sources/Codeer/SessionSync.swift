import Foundation
import os

/// 一次同步的落点计划
/// - pairs: 源 conversationId → 目标副本 conversationId
/// - updated: 走「更新已有副本」的源会话（文件要做 jsonl 合并，不能整文件覆盖）
struct SyncCopyPlan {
    struct Pair {
        let source: String
        let new: String
        let updated: Bool
        /// 源会话是 4.x 旧格式（runtimeProvider = codebuddy-ide-4），内容在
        /// CodeBuddyExtension/Data/<uid>/... 旧目录，要按旧布局复制
        let legacy: Bool
    }

    var pairs: [Pair] = []
    var isEmpty: Bool { pairs.isEmpty }
    var updatedCount: Int { pairs.filter { $0.updated }.count }
}

/// 会话同步（M2）：通过 CodeBuddy 主进程的 SessionBusV2 复制会话到目标账号
///
/// CodeBuddy 5.0 起会话元数据从「内存 Map + ItemTable」改为
/// `~/.codebuddy/codebuddy.db`（SQLite，catalog），IPC 也换成了
/// `codebuddy:sessionBus:v2:*`，旧的 `codebuddy:getSession` 通道已删除。
/// 这里不再碰内部私有字段，只调用服务自身的方法：
/// - 读：`catalog().getSnapshot(userId)`（只返回未删除、非空壳会话）
/// - 写：`upsertFromMain({operation:'create'|'touch'|'rename'})` / `deleteFromMain`
/// - 服务对象：handler 闭包 → Module 作用域 → 找原型带 getV2ReconcileData 的类 →
///   Runtime.queryObjects 取实例（不扫堆、不改原型）
///
/// 会话内容（5.0 新布局，全账号共用）：
/// - `~/.codebuddy/projects/<项目>/<conversationId>.jsonl` + `.file-rollback.ndjson`
/// - `~/.codebuddy/projects/<项目>/<conversationId>/`（tool-results 等）
/// - `~/.codebuddy/file-history/<conversationId>/`
/// - `~/.codebuddy/workspace/sessions/<conversationId>/`
final class SessionSync {
    static let shared = SessionSync()

    struct SessionEntry {
        let conversationId: String
        let userId: String
        let title: String
        let cwd: String
        let status: String
        let updatedAt: Date
        let createdAt: Date
        let type: String
        let displayCwd: String?
        let workspaceUri: String?
        let workspaceDisplayName: String?
        let workspaceAuthority: String?
        let runtimeProvider: String?

        var isBusy: Bool { Self.busyStatuses.contains(status) }
        static let busyStatuses: Set<String> = ["Working", "Planning", "Awaiting"]
    }

    /// jsonl 合并统计（SyncAudit 复用）
    struct MergeStats {
        var source = 0
        var target = 0
        var common = 0
        var result = 0
        var copiedFiles = 0
    }

    private var serviceObjectId: String?
    private var client: CDPClient?
    private let lock = NSLock()

    private func currentObjectId() -> String? {
        lock.lock(); defer { lock.unlock() }
        return serviceObjectId
    }

    // MARK: - 连接与服务发现

    /// 连接主进程并定位 SessionBusV2 实例；幂等
    func ensureConnected() async throws {
        lock.lock()
        let connected = client != nil && serviceObjectId != nil
        lock.unlock()
        if connected { return }

        guard let target = try await findNodeTarget() else { throw NativeAuthError.noNodeTarget }
        guard let ws = target["webSocketDebuggerUrl"] as? String,
              let url = URL(string: ws) else { throw NativeAuthError.noNodeTarget }

        let client = CDPClient()
        do {
            try await client.connect(wsURL: url)
            let objectId = try await Self.findSessionService(client: client)
            lock.lock()
            self.client = client
            self.serviceObjectId = objectId
            lock.unlock()
            NSLog("[SessionSync] 已连接主进程会话服务")
        } catch {
            client.close()
            throw error
        }
    }

    func invalidate() {
        lock.lock(); defer { lock.unlock() }
        client?.close()
        client = nil
        serviceObjectId = nil
    }

    private func findNodeTarget() async throws -> [String: Any]? {
        let url = URL(string: "http://127.0.0.1:\(NativeAuth.debugPort)/json/list")!
        let (data, resp) = try await URLSession.shared.data(from: url)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200,
              let arr = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw NativeAuthError.noNodeTarget
        }
        return arr.first { ($0["type"] as? String) == "node" }
    }

    /// 从 `codebuddy:sessionBus:v2:list` handler 的闭包链找到 Module 作用域，
    /// 再在其中枚举 class 构造器，用原型签名定位 SessionBusV2，最后 queryObjects 取实例
    private static func findSessionService(client: CDPClient) async throws -> String {
        let handlerExpr = "process.getBuiltinModule('module').createRequire(process.execPath)('electron')"
            + ".ipcMain._invokeHandlers.get('codebuddy:sessionBus:v2:list')"
        let rootPayload = try await unwrap(client.send(method: "Runtime.evaluate", params: [
            "expression": handlerExpr,
            "objectGroup": "codeer-sessions",
        ]))
        guard let root = rootPayload["result"] as? [String: Any],
              root["type"] as? String == "function",
              let rootId = root["objectId"] as? String else {
            throw NativeAuthError.evalFailed("未找到会话服务入口")
        }

        // handler 闭包 → listener → Module 作用域
        let moduleScopeId = try await moduleScopeId(client: client, functionId: rootId, maxHops: 3)
        let members = (try await props(client, moduleScopeId))["result"] as? [[String: Any]] ?? []

        var fast: [String] = []
        var all: [String] = []
        for member in members {
            guard let value = member["value"] as? [String: Any],
                  value["type"] as? String == "function",
                  let id = value["objectId"] as? String else { continue }
            let desc = value["description"] as? String ?? ""
            guard desc.hasPrefix("class") else { continue }
            all.append(id)
            if desc.contains("_onDidChangeCatalog") { fast.append(id) }
        }
        // 先按特征串筛（当前版本只有 1 个），失败再全量匹配，避免升级后字段变了就挂
        for candidate in (fast.isEmpty ? Array(all.prefix(1500)) : fast) {
            let protoProps = try await props(client, candidate)
            guard let proto = (protoProps["result"] as? [[String: Any]])?
                .first(where: { ($0["name"] as? String) == "prototype" }),
                let value = proto["value"] as? [String: Any],
                let protoId = value["objectId"] as? String else { continue }
            let check = try await unwrap(client.send(method: "Runtime.callFunctionOn", params: [
                "objectId": protoId,
                "functionDeclaration": "function(){return typeof this.getV2ReconcileData==='function'&&typeof this.enqueueV2Write==='function'&&typeof this.catalog==='function';}",
                "returnByValue": true,
            ]))
            guard (check["result"] as? [String: Any])?["value"] as? Bool == true else { continue }

            let instances = try await unwrap(client.send(method: "Runtime.queryObjects", params: [
                "prototypeObjectId": protoId,
                "objectGroup": "codeer-sessions",
            ]))
            guard let objects = instances["objects"] as? [String: Any],
                  let arrayId = objects["objectId"] as? String else {
                throw NativeAuthError.evalFailed("会话服务实例不可用")
            }
            let arrayProps = (try await props(client, arrayId))["result"] as? [[String: Any]] ?? []
            for item in arrayProps {
                guard let v = item["value"] as? [String: Any],
                      v["type"] as? String == "object",
                      (v["subtype"] as? String) == nil,
                      let objectId = v["objectId"] as? String else { continue }
                return objectId
            }
            throw NativeAuthError.evalFailed("会话服务实例不存在")
        }
        throw NativeAuthError.evalFailed("会话服务版本不兼容")
    }

    /// 沿闭包链找到描述为 Module 的作用域对象
    private static func moduleScopeId(client: CDPClient, functionId: String, maxHops: Int) async throws -> String {
        var current = functionId
        for _ in 0..<maxHops {
            guard let scopesId = try await scopesObjectId(client, functionId: current) else { break }
            let list = (try await props(client, scopesId))["result"] as? [[String: Any]] ?? []
            for scope in list {
                guard let value = scope["value"] as? [String: Any],
                      let id = value["objectId"] as? String else { continue }
                if (value["description"] as? String) == "Module" { return id }
            }
            // 本层没有 Module：进入第一个含函数的 Closure 再走一层（listener）
            var next: String?
            for scope in list {
                guard let value = scope["value"] as? [String: Any],
                      (value["description"] as? String)?.contains("Closure") == true,
                      let id = value["objectId"] as? String else { continue }
                let inner = (try await props(client, id))["result"] as? [[String: Any]] ?? []
                if let fn = inner.first(where: { (($0["value"] as? [String: Any])?["type"] as? String) == "function" }),
                   let fnValue = fn["value"] as? [String: Any],
                   let fnId = fnValue["objectId"] as? String {
                    next = fnId
                    break
                }
            }
            guard let next else { break }
            current = next
        }
        throw NativeAuthError.evalFailed("会话服务作用域不可用")
    }

    private static func scopesObjectId(_ client: CDPClient, functionId: String) async throws -> String? {
        let payload = try await props(client, functionId)
        guard let internals = payload["internalProperties"] as? [[String: Any]],
              let entry = internals.first(where: { ($0["name"] as? String) == "[[Scopes]]" }),
              let value = entry["value"] as? [String: Any],
              let id = value["objectId"] as? String else { return nil }
        return id
    }

    private static func props(_ client: CDPClient, _ objectId: String) async throws -> [String: Any] {
        try await unwrap(client.send(method: "Runtime.getProperties", params: [
            "objectId": objectId,
            "ownProperties": true,
        ]))
    }

    // MARK: - 会话读取

    /// 读取指定账号的会话列表（catalog 只返回未删除、非空壳会话）
    func listSessions(for userId: String) async throws -> [SessionEntry] {
        guard !userId.isEmpty else { return [] }
        try await ensureConnected()
        guard let client, let objectId = currentObjectId() else { throw NativeAuthError.notConnected }

        let value = try await callOnService(
            client: client, objectId: objectId,
            fn: """
            async function(uid) {
              const catalog = await this.catalog();
              const snapshot = await catalog.getSnapshot(uid);
              return snapshot.sessions;
            }
            """,
            arguments: [userId], awaitPromise: true
        )
        guard let rows = value as? [[String: Any]] else { return [] }
        // 空壳会话（CodeBuddy 打开聊天面板就建一条，没发消息时 jsonl 为 0 字节、没有标题）
        // 不进同步列表：复制过去也只是个空条目
        let projectDirs = Self.projectDirectories()

        return rows.compactMap { row -> SessionEntry? in
            guard let conversationId = row["conversationId"] as? String, !conversationId.isEmpty else { return nil }
            let updatedMs = (row["updatedAt"] as? Double) ?? 0
            let createdMs = (row["createdAt"] as? Double) ?? 0
            let rawTitle = (row["customTitle"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? (row["title"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let provider = row["runtimeProvider"] as? String
            if rawTitle == nil, provider != "codebuddy-ide-4" {
                let file = projectDirs[conversationId]?.appendingPathComponent("\(conversationId).jsonl")
                let size = file
                    .flatMap { (try? FileManager.default.attributesOfItem(atPath: $0.path))?[.size] as? NSNumber }?
                    .intValue ?? 0
                if size == 0 { return nil }
            }
            return SessionEntry(
                conversationId: conversationId,
                userId: (row["userId"] as? String) ?? "",
                title: rawTitle ?? "(未命名会话)",
                cwd: (row["cwd"] as? String) ?? "",
                status: (row["status"] as? String) ?? "",
                updatedAt: Date(timeIntervalSince1970: updatedMs / 1000),
                createdAt: Date(timeIntervalSince1970: createdMs / 1000),
                type: (row["type"] as? String) ?? "craft",
                displayCwd: row["displayCwd"] as? String,
                workspaceUri: row["workspaceUri"] as? String,
                workspaceDisplayName: row["workspaceDisplayName"] as? String,
                workspaceAuthority: row["workspaceAuthority"] as? String,
                runtimeProvider: provider
            )
        }.sorted { $0.updatedAt > $1.updatedAt }
    }

    // MARK: - 会话写入（复制到目标账号）

    /// 复制会话到目标账号
    /// - 首次复制：新 conversationId + 同内容文件，记血缘账本
    /// - 重复复制（账本里已有副本且未删除）：原地更新标题/排序时间，文件走 jsonl 合并
    func copySessions(entries: [SessionEntry], to targetUserId: String) async throws -> SyncCopyPlan {
        let selected = entries.filter { $0.userId != targetUserId }
        guard !selected.isEmpty else { return SyncCopyPlan() }
        try await ensureConnected()
        guard let client, let objectId = currentObjectId() else { throw NativeAuthError.notConnected }

        let payload: [[String: Any]] = selected.map { entry in
            var row: [String: Any] = [
                "conversationId": entry.conversationId,
                "userId": entry.userId,
                "cwd": entry.cwd,
                "title": entry.title,
                "type": entry.type,
                "createdAt": Int(entry.createdAt.timeIntervalSince1970 * 1000),
                "updatedAt": Int(entry.updatedAt.timeIntervalSince1970 * 1000),
                "runtimeProvider": entry.runtimeProvider ?? "cbc",
            ]
            if let v = entry.displayCwd { row["displayCwd"] = v }
            if let v = entry.workspaceUri { row["workspaceUri"] = v }
            if let v = entry.workspaceDisplayName { row["workspaceDisplayName"] = v }
            if let v = entry.workspaceAuthority { row["authority"] = v }
            return row
        }
        var copies: [String: String] = [:]
        for entry in selected {
            if let copyId = LineageStore.shared.copyConvId(targetUid: targetUserId, sourceConvId: entry.conversationId) {
                copies[entry.conversationId] = copyId
            }
        }

        let value = try await callOnService(
            client: client, objectId: objectId,
            fn: Self.copySessionsSource,
            arguments: [payload, targetUserId, copies], awaitPromise: true
        )
        guard let result = value as? [String: Any] else {
            throw NativeAuthError.evalFailed("会话写入未返回结果")
        }
        let created = result["created"] as? [[String: Any]] ?? []
        let updated = result["updated"] as? [[String: Any]] ?? []
        let failed = result["failed"] as? [[String: Any]] ?? []

        for item in failed {
            NSLog("[SessionSync] 同步失败（%@）：%@",
                  (item["source"] as? String ?? "?").prefix(8) as NSString,
                  (item["reason"] as? String ?? "未知") as NSString)
        }

        var plan = SyncCopyPlan()
        let sourceUidById = Dictionary(selected.map { ($0.conversationId, $0.userId) }, uniquingKeysWith: { a, _ in a })
        let entryById = Dictionary(selected.map { ($0.conversationId, $0) }, uniquingKeysWith: { a, _ in a })
        func record(_ item: [String: Any], updated: Bool) {
            guard let source = item["source"] as? String, let copyId = item["copy"] as? String else { return }
            plan.pairs.append(SyncCopyPlan.Pair(
                source: source,
                new: copyId,
                updated: updated,
                legacy: entryById[source]?.runtimeProvider == "codebuddy-ide-4"
            ))
            let sourceUid = sourceUidById[source] ?? ""
            LineageStore.shared.record(
                targetUid: targetUserId, sourceUid: sourceUid,
                sourceConvId: source, copyConvId: copyId
            )
            // 反向记一笔：以后从副本同步回源账号时，合并回原会话而不是再新建一条
            if !sourceUid.isEmpty {
                LineageStore.shared.record(
                    targetUid: sourceUid, sourceUid: targetUserId,
                    sourceConvId: copyId, copyConvId: source
                )
            }
        }
        for item in created { record(item, updated: false) }
        for item in updated { record(item, updated: true) }

        NSLog("[SessionSync] 已写入 %d 条会话到 %@（新建 %d，更新 %d，失败 %d）",
              plan.pairs.count, targetUserId, created.count, updated.count, failed.count)
        if plan.isEmpty, let reason = failed.first?["reason"] as? String {
            throw NativeAuthError.evalFailed(reason)
        }
        return plan
    }

    /// 删除会话（走官方写通道：软删 + 广播）
    /// - Parameter userId: 会话归属账号（catalog 按 user_id 隔离）
    func deleteSessions(ids: [String], for userId: String) async throws {
        guard !ids.isEmpty, !userId.isEmpty else { return }
        try await ensureConnected()
        guard let client, let objectId = currentObjectId() else { throw NativeAuthError.notConnected }

        let value = try await callOnService(
            client: client, objectId: objectId,
            fn: """
            async function(ids, uid) {
              const catalog = await this.catalog();
              const out = { deleted: [], failed: [] };
              for (const id of ids) {
                try {
                  const owned = await catalog.getOwned(id, uid);
                  if (!owned || owned.deletedAt !== undefined) {
                    out.failed.push({ id: id, reason: 'not_found' });
                    continue;
                  }
                  const res = await this.deleteFromMain({ conversationId: id, userId: uid, origin: 'codeer' });
                  if (res && res.success) out.deleted.push(id);
                  else out.failed.push({ id: id, reason: (res && res.reason) || 'delete_failed' });
                } catch (err) {
                  out.failed.push({ id: id, reason: String((err && err.message) || err) });
                }
              }
              return out;
            }
            """,
            arguments: [ids, userId], awaitPromise: true
        )
        guard let result = value as? [String: Any] else { return }
        if let failed = result["failed"] as? [[String: Any]], !failed.isEmpty {
            throw NativeAuthError.evalFailed(failed.first?["reason"] as? String ?? "删除失败")
        }
        NSLog("[SessionSync] 已删除 %d 条会话", (result["deleted"] as? [String])?.count ?? 0)
    }

    // MARK: - 会话内容文件（5.0 新布局）

    private static func configRoot() -> URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codebuddy")
    }
    private static func projectsRoot() -> URL { configRoot().appendingPathComponent("projects") }
    private static func fileHistoryRoot() -> URL { configRoot().appendingPathComponent("file-history") }
    private static func workspaceSessionsRoot() -> URL {
        configRoot().appendingPathComponent("workspace/sessions")
    }

    /// 把源会话内容复制到副本（jsonl 里的 sessionId 换成副本 id）
    /// - 5.0 新格式（cbc）：复制 `~/.codebuddy` 下的 jsonl / tool-results / file-history / workspace 备份
    /// - 4.x 旧格式（codebuddy-ide-4）：内容还在旧账号目录树，按旧布局复制并登记项目 index
    func copySessionFiles(plan: SyncCopyPlan, sourceUid: String, targetUid: String) throws {
        guard !plan.pairs.isEmpty else { return }
        var copied = 0
        let modern = plan.pairs.filter { !$0.legacy }
        let legacy = plan.pairs.filter { $0.legacy }
        if !modern.isEmpty {
            copied += try copyModernSessionFiles(pairs: modern)
        }
        if !legacy.isEmpty {
            copied += try copyLegacySessionFiles(pairs: legacy, sourceUid: sourceUid, targetUid: targetUid)
        }
        NSLog("[SessionSync] 会话内容复制完成：%d 个文件", copied)
    }

    /// 5.0 新布局
    private func copyModernSessionFiles(pairs: [SyncCopyPlan.Pair]) throws -> Int {
        let fm = FileManager.default
        let projectDirs = Self.projectDirectories()
        var copied = 0

        for pair in pairs {
            guard let projectDir = projectDirs[pair.source] else {
                NSLog("[SessionSync] 源会话文件不存在，跳过：%@", pair.source)
                continue
            }
            let srcJSONL = projectDir.appendingPathComponent("\(pair.source).jsonl")
            let dstJSONL = projectDir.appendingPathComponent("\(pair.new).jsonl")

            if fm.fileExists(atPath: dstJSONL.path) {
                let stats = try Self.mergeJSONL(
                    source: srcJSONL, target: dstJSONL,
                    rebindOld: pair.source, rebindNew: pair.new
                )
                copied += stats.copiedFiles
                NSLog("[SessionSync] 已合并会话内容「%@」：源 %d + 副本 %d → %d 条",
                      String(pair.new.prefix(8)), stats.source, stats.target, stats.result)
            } else {
                try Self.copyTextFile(from: srcJSONL, to: dstJSONL, replacing: pair.source, with: pair.new)
                copied += 1
            }

            // 回滚日志 / meta：副本已有就保留，避免覆盖副本后续的编辑记录
            for suffix in [".file-rollback.ndjson", ".meta.json"] {
                let src = projectDir.appendingPathComponent("\(pair.source)\(suffix)")
                let dst = projectDir.appendingPathComponent("\(pair.new)\(suffix)")
                guard fm.fileExists(atPath: src.path), !fm.fileExists(atPath: dst.path) else { continue }
                try Self.copyTextFile(from: src, to: dst, replacing: pair.source, with: pair.new)
                copied += 1
            }

            copied += try Self.mergeDirectory(
                from: projectDir.appendingPathComponent(pair.source),
                to: projectDir.appendingPathComponent(pair.new),
                replacing: pair.source, with: pair.new
            )
            copied += try Self.mergeDirectory(
                from: Self.fileHistoryRoot().appendingPathComponent(pair.source),
                to: Self.fileHistoryRoot().appendingPathComponent(pair.new),
                replacing: pair.source, with: pair.new
            )
            copied += try Self.mergeDirectory(
                from: Self.workspaceSessionsRoot().appendingPathComponent(pair.source),
                to: Self.workspaceSessionsRoot().appendingPathComponent(pair.new),
                replacing: pair.source, with: pair.new
            )
        }
        return copied
    }

    // MARK: - 4.x 旧格式内容（codebuddy-ide-4）

    /// 旧内容目录：history/plan-task/check-point/file-tree
    private static let legacyContentDirs = ["history", "plan-task", "check-point", "file-tree"]

    private static func legacyIdeRoot(_ uid: String) -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/CodeBuddyExtension/Data/\(uid)/CodeBuddyIDE/\(uid)")
    }

    /// 旧格式复制：按账号目录树复制，JSON 内 sessionId/conversationId 重绑，
    /// history 更新走消息级合并（项目 index 的 lastMessageAt 同步前推）
    private func copyLegacySessionFiles(pairs: [SyncCopyPlan.Pair], sourceUid: String, targetUid: String) throws -> Int {
        let fm = FileManager.default
        let srcRoot = Self.legacyIdeRoot(sourceUid)
        let dstRoot = Self.legacyIdeRoot(targetUid)
        var copiedFiles = 0
        NSLog("[SessionSync] 旧格式会话：源 %@（%@），目标 %@，%d 条",
              srcRoot.path, fm.fileExists(atPath: srcRoot.path) ? "存在" : "不存在",
              dstRoot.path, pairs.count)

        for pair in pairs {
            for dir in Self.legacyContentDirs {
                let projectRoot = srcRoot.appendingPathComponent(dir)
                let projectDirs = (try? fm.contentsOfDirectory(at: projectRoot, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
                for projectDir in projectDirs where ((try? projectDir.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory) == true {
                    let srcConv = projectDir.appendingPathComponent(pair.source)
                    guard fm.fileExists(atPath: srcConv.path) else { continue }
                    let dstConv = dstRoot
                        .appendingPathComponent(dir)
                        .appendingPathComponent(projectDir.lastPathComponent)
                        .appendingPathComponent(pair.new)
                    if dir == "history", pair.updated, fm.fileExists(atPath: dstConv.path) {
                        let stats = try Self.mergeLegacyConversation(
                            sourceDir: srcConv, targetDir: dstConv,
                            rebindOld: pair.source, rebindNew: pair.new
                        )
                        copiedFiles += stats.copiedFiles
                        NSLog("[SessionSync] 已合并旧格式会话「%@」：源 %d + 目标 %d → %d 条",
                              String(pair.new.prefix(8)), stats.source, stats.target, stats.result)
                        Self.touchProjectIndex(
                            projectIndexURL: dstConv.deletingLastPathComponent().appendingPathComponent("index.json"),
                            convId: pair.new
                        )
                    } else {
                        try fm.createDirectory(at: dstConv, withIntermediateDirectories: true)
                        copiedFiles += try Self.copyLegacyTree(from: srcConv, to: dstConv, rebindOld: pair.source, rebindNew: pair.new)
                    }
                    Self.registerInProjectIndex(
                        sourceIndexURL: projectDir.appendingPathComponent("index.json"),
                        targetIndexURL: dstConv.deletingLastPathComponent().appendingPathComponent("index.json"),
                        sourceId: pair.source, newId: pair.new
                    )
                }
            }
        }
        return copiedFiles
    }

    /// 旧格式消息级合并（index.json + messages/*.json）
    static func mergeLegacyConversation(sourceDir: URL, targetDir: URL, rebindOld: String, rebindNew: String) throws -> MergeStats {
        let fm = FileManager.default
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoPlain = ISO8601DateFormatter()
        isoPlain.formatOptions = [.withInternetDateTime]

        func readIndex(_ dir: URL) -> (messages: [[String: Any]], requests: [[String: Any]], raw: [String: Any]) {
            guard let data = try? Data(contentsOf: dir.appendingPathComponent("index.json")),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return ([], [], ["messages": [[String: Any]](), "requests": [[String: Any]]()])
            }
            return (obj["messages"] as? [[String: Any]] ?? [], obj["requests"] as? [[String: Any]] ?? [], obj)
        }

        func messageTime(_ convDir: URL, _ id: String) -> Double? {
            let file = convDir.appendingPathComponent("messages").appendingPathComponent(id + ".json")
            guard let data = try? Data(contentsOf: file),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            if let s = obj["createdAt"] as? String {
                if let d = iso.date(from: s) ?? isoPlain.date(from: s) { return d.timeIntervalSince1970 }
                let df = DateFormatter()
                df.dateFormat = "yyyy-MM-dd HH:mm:ss"
                if let d = df.date(from: s) { return d.timeIntervalSince1970 }
            }
            if let n = obj["createdAt"] as? Double { return n > 1e12 ? n / 1000 : n }
            return nil
        }

        let src = readIndex(sourceDir)
        let dst = readIndex(targetDir)
        var stats = MergeStats()
        stats.source = src.messages.count
        stats.target = dst.messages.count

        let srcMsgs = sourceDir.appendingPathComponent("messages")
        let dstMsgs = targetDir.appendingPathComponent("messages")
        try fm.createDirectory(at: dstMsgs, withIntermediateDirectories: true)

        var targetIds = Set(dst.messages.compactMap { $0["id"] as? String })
        stats.common = src.messages.reduce(0) { acc, m in
            ((m["id"] as? String).map { targetIds.contains($0) } ?? false) ? acc + 1 : acc
        }

        for msg in src.messages {
            guard let id = msg["id"] as? String, !targetIds.contains(id) else { continue }
            let from = srcMsgs.appendingPathComponent(id + ".json")
            let to = dstMsgs.appendingPathComponent(id + ".json")
            guard fm.fileExists(atPath: from.path), !fm.fileExists(atPath: to.path) else { continue }
            try copyFileReBinding(from: from, to: to, old: rebindOld, new: rebindNew)
            stats.copiedFiles += 1
        }

        var merged: [(msg: [String: Any], time: Double, seq: Int)] = []
        var seq = 0
        for m in dst.messages {
            guard let id = m["id"] as? String else { continue }
            merged.append((m, messageTime(targetDir, id) ?? .greatestFiniteMagnitude, seq))
            seq += 1
        }
        let dstOnlyIds = targetIds
        for m in src.messages {
            guard let id = m["id"] as? String, !dstOnlyIds.contains(id) else { continue }
            merged.append((m, messageTime(sourceDir, id) ?? .greatestFiniteMagnitude, seq))
            seq += 1
        }
        merged.sort { a, b in a.time == b.time ? a.seq < b.seq : a.time < b.time }
        stats.result = merged.count

        var reqTime: [String: Double] = [:]
        func requestTime(_ r: [String: Any], _ convDir: URL) -> Double {
            let ids = (r["messages"] as? [String]) ?? []
            return ids.compactMap { messageTime(convDir, $0) }.min() ?? .greatestFiniteMagnitude
        }
        var reqMap: [String: [String: Any]] = [:]
        var reqSeq: [String: Int] = [:]
        var rseq = 0
        for r in dst.requests {
            guard let id = r["id"] as? String, reqMap[id] == nil else { continue }
            reqMap[id] = r
            reqSeq[id] = rseq; rseq += 1
            reqTime[id] = requestTime(r, targetDir)
        }
        for r in src.requests {
            guard let id = r["id"] as? String, reqMap[id] == nil else { continue }
            reqMap[id] = r
            reqSeq[id] = rseq; rseq += 1
            reqTime[id] = requestTime(r, sourceDir)
        }
        let orderedRequests = reqMap.values.sorted { a, b in
            let ida = a["id"] as? String ?? "", idb = b["id"] as? String ?? ""
            let ta = reqTime[ida] ?? .greatestFiniteMagnitude
            let tb = reqTime[idb] ?? .greatestFiniteMagnitude
            return ta == tb ? (reqSeq[ida] ?? 0) < (reqSeq[idb] ?? 0) : ta < tb
        }

        var out = dst.raw
        out["messages"] = merged.map { $0.msg }
        out["requests"] = orderedRequests
        let data = try JSONSerialization.data(withJSONObject: out, options: [])
        try data.write(to: targetDir.appendingPathComponent("index.json"), options: .atomic)

        return stats
    }

    static func touchProjectIndex(projectIndexURL: URL, convId: String) {
        guard let data = try? Data(contentsOf: projectIndexURL),
              var obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              var convs = obj["conversations"] as? [[String: Any]] else { return }
        let iso = ISO8601DateFormatter()
        let now = iso.string(from: Date())
        var touched = false
        for index in convs.indices where (convs[index]["id"] as? String) == convId {
            convs[index]["lastMessageAt"] = now
            touched = true
        }
        guard touched, let out = try? JSONSerialization.data(withJSONObject: obj) else { return }
        try? out.write(to: projectIndexURL, options: .atomic)
    }

    static func copyFileReBinding(from src: URL, to dst: URL, old: String, new: String) throws {
        var data = try Data(contentsOf: src)
        if src.pathExtension.lowercased() == "json",
           let obj = try? JSONSerialization.jsonObject(with: data) {
            let rebound = rebindIds(obj, old: old, new: new)
            if let out = try? JSONSerialization.data(withJSONObject: rebound, options: [.sortedKeys]) {
                data = out
            }
        }
        try FileManager.default.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: dst, options: .atomic)
    }

    static func registerInProjectIndex(sourceIndexURL: URL, targetIndexURL: URL, sourceId: String, newId: String) {
        let fm = FileManager.default
        guard let srcData = try? Data(contentsOf: sourceIndexURL),
              let srcObj = (try? JSONSerialization.jsonObject(with: srcData)) as? [String: Any],
              let convs = srcObj["conversations"] as? [[String: Any]] else {
            return
        }
        guard var item = convs.first(where: { ($0["id"] as? String) == sourceId }) else { return }
        item["id"] = newId
        if (item["originalId"] as? String) == nil {
            item["originalId"] = sourceId
        }

        var dstObj: [String: Any]
        if let dstData = try? Data(contentsOf: targetIndexURL),
           let obj = try? JSONSerialization.jsonObject(with: dstData) as? [String: Any] {
            dstObj = obj
        } else {
            dstObj = ["conversations": [[String: Any]](), "current": NSNull()]
        }
        var dstConvs = (dstObj["conversations"] as? [[String: Any]]) ?? []
        guard !dstConvs.contains(where: { ($0["id"] as? String) == newId }) else { return }
        dstConvs.append(item)
        dstObj["conversations"] = dstConvs

        guard let out = try? JSONSerialization.data(withJSONObject: dstObj, options: [.prettyPrinted]) else { return }
        try? fm.createDirectory(at: targetIndexURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? out.write(to: targetIndexURL, options: .atomic)
    }

    static func copyLegacyTree(from src: URL, to dst: URL, rebindOld: String, rebindNew: String) throws -> Int {
        let fm = FileManager.default
        try fm.createDirectory(at: dst, withIntermediateDirectories: true)
        var count = 0
        for item in try fm.contentsOfDirectory(at: src, includingPropertiesForKeys: [.isDirectoryKey]) {
            let dstItem = dst.appendingPathComponent(item.lastPathComponent)
            if (try? item.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                count += try copyLegacyTree(from: item, to: dstItem, rebindOld: rebindOld, rebindNew: rebindNew)
                continue
            }
            var data = try Data(contentsOf: item)
            if item.pathExtension.lowercased() == "json",
               let obj = try? JSONSerialization.jsonObject(with: data) {
                let rebound = rebindIds(obj, old: rebindOld, new: rebindNew)
                if let out = try? JSONSerialization.data(withJSONObject: rebound, options: [.sortedKeys]) {
                    data = out
                }
            }
            try data.write(to: dstItem, options: .atomic)
            count += 1
        }
        return count
    }

    /// 深度遍历：sessionId/conversationId/ownerConversationId 键的值若等于旧 id 则替换为新 id
    static func rebindIds(_ value: Any, old: String, new: String) -> Any {
        if let dict = value as? [String: Any] {
            var out: [String: Any] = [:]
            for (k, v) in dict {
                let keyLower = k.lowercased()
                if let s = v as? String, s == old,
                   keyLower.contains("session") || keyLower.contains("conversation") || keyLower.contains("owner") {
                    out[k] = new
                } else {
                    out[k] = rebindIds(v, old: old, new: new)
                }
            }
            return out
        }
        if let arr = value as? [Any] {
            return arr.map { rebindIds($0, old: old, new: new) }
        }
        return value
    }

    /// conversationId → 所在项目目录（`~/.codebuddy/projects/<项目>/<id>.jsonl`）
    private static func projectDirectories() -> [String: URL] {
        let fm = FileManager.default
        var map: [String: URL] = [:]
        guard let dirs = try? fm.contentsOfDirectory(
            at: projectsRoot(), includingPropertiesForKeys: [.isDirectoryKey]
        ) else { return map }
        for dir in dirs {
            guard (try? dir.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true,
                  let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { continue }
            for file in files where file.pathExtension == "jsonl" {
                map[file.deletingPathExtension().lastPathComponent] = dir
            }
        }
        return map
    }

    /// 复制目录：目标不存在整份复制，已存在只补目标缺少的文件
    @discardableResult
    private static func mergeDirectory(from src: URL, to dst: URL, replacing old: String, with new: String) throws -> Int {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: src.path, isDirectory: &isDir), isDir.boolValue else { return 0 }
        var count = 0
        let items = (try? fm.contentsOfDirectory(at: src, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        for item in items {
            let target = dst.appendingPathComponent(item.lastPathComponent)
            if (try? item.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                count += try mergeDirectory(from: item, to: target, replacing: old, with: new)
                continue
            }
            guard !fm.fileExists(atPath: target.path) else { continue }
            try fm.createDirectory(at: dst, withIntermediateDirectories: true)
            let ext = item.pathExtension.lowercased()
            if ["json", "jsonl", "ndjson"].contains(ext) {
                try copyTextFile(from: item, to: target, replacing: old, with: new)
            } else {
                try fm.copyItem(at: item, to: target)
            }
            count += 1
        }
        return count
    }

    /// 复制文本文件并替换会话 id；非文本按二进制直接复制
    private static func copyTextFile(from src: URL, to dst: URL, replacing old: String, with new: String) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: src),
           let text = String(data: data, encoding: .utf8) {
            let replaced = text.replacingOccurrences(of: old, with: new)
            try Data(replaced.utf8).write(to: dst, options: .atomic)
        } else {
            try fm.copyItem(at: src, to: dst)
        }
    }

    /// 按消息 id 合并两份 jsonl：目标已有的保留，源独有的补进来，最后按 timestamp 排序
    static func mergeJSONL(source: URL, target: URL, rebindOld: String, rebindNew: String) throws -> MergeStats {
        func lines(_ url: URL) -> [String] {
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
            return text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        }
        func messageKey(_ line: String) -> String {
            if let data = line.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let id = obj["id"] as? String, !id.isEmpty { return id }
            return line
        }
        func timestamp(_ line: String) -> Double {
            if let data = line.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let t = obj["timestamp"] as? Double { return t }
            return 0
        }

        let sourceLines = lines(source).map { $0.replacingOccurrences(of: rebindOld, with: rebindNew) }
        let targetLines = lines(target)
        var seen = Set<String>()
        var merged: [String] = []
        for line in targetLines {
            let key = messageKey(line)
            guard seen.insert(key).inserted else { continue }
            merged.append(line)
        }
        let common = sourceLines.filter { seen.contains(messageKey($0)) }.count
        var added = 0
        for line in sourceLines {
            let key = messageKey(line)
            guard seen.insert(key).inserted else { continue }
            merged.append(line)
            added += 1
        }
        let ordered = merged.enumerated().sorted { a, b in
            let ta = timestamp(a.element), tb = timestamp(b.element)
            if ta == tb { return a.offset < b.offset }
            return ta < tb
        }.map(\.element)

        try FileManager.default.createDirectory(
            at: target.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try Data(ordered.joined(separator: "\n").utf8).write(to: target, options: .atomic)

        var stats = MergeStats()
        stats.source = sourceLines.count
        stats.target = targetLines.count
        stats.common = common
        stats.result = ordered.count
        stats.copiedFiles = added
        return stats
    }

    // MARK: - 官方写入脚本

    private static let copySessionsSource = """
    async function(entries, targetUid, copies) {
      const uuid = () => process.getBuiltinModule('crypto').randomUUID();
      const catalog = await this.catalog();
      const out = { created: [], updated: [], failed: [] };
      for (const e of entries) {
        if (!e || !e.conversationId) continue;
        if (e.userId === targetUid) {
          out.failed.push({ source: e.conversationId, reason: 'same_account' });
          continue;
        }
        const candidate = copies[e.conversationId];
        let owned = null;
        try { if (candidate) owned = await catalog.getOwned(candidate, targetUid); } catch (_) {}
        if (owned && owned.deletedAt !== undefined) owned = null;
        try {
          if (!owned) {
            const copyId = uuid();
            const created = await this.upsertFromMain({
              operation: 'create', conversationId: copyId, userId: targetUid,
              cwd: e.cwd, displayCwd: e.displayCwd,
              workspaceUri: e.workspaceUri, workspaceDisplayName: e.workspaceDisplayName,
              authority: e.authority, type: e.type || 'craft', title: e.title || '',
              status: 'Completed', createdAt: e.createdAt,
              runtimeProvider: e.runtimeProvider || 'cbc', runtimeSessionId: copyId,
              origin: 'codeer-sync'
            });
            if (!created || !created.success) throw new Error((created && created.reason) || 'create_failed');
            let revision = created.revision;
            const touched = await this.upsertFromMain({
              operation: 'touch', conversationId: copyId, userId: targetUid,
              origin: 'codeer-sync', expectedRevision: revision,
              eventId: uuid(), occurredAt: e.updatedAt
            });
            if (touched && touched.success) revision = touched.revision;
            out.created.push({ source: e.conversationId, copy: copyId });
          } else {
            const copyId = owned.conversationId || candidate;
            let revision = owned.revision;
            const currentTitle = owned.customTitle !== undefined ? owned.customTitle : owned.title;
            if ((currentTitle || '') !== (e.title || '')) {
              const renamed = await this.upsertFromMain({
                operation: 'rename', conversationId: copyId, userId: targetUid,
                origin: 'codeer-sync', expectedRevision: revision, customTitle: e.title || ''
              });
              if (renamed && renamed.success) revision = renamed.revision;
            }
            const touched = await this.upsertFromMain({
              operation: 'touch', conversationId: copyId, userId: targetUid,
              origin: 'codeer-sync', expectedRevision: revision,
              eventId: uuid(), occurredAt: e.updatedAt
            });
            if (touched && !touched.success) throw new Error(touched.reason || 'touch_failed');
            out.updated.push({ source: e.conversationId, copy: copyId });
          }
        } catch (err) {
          out.failed.push({ source: e.conversationId, reason: String((err && err.message) || err) });
        }
      }
      return out;
    }
    """

    // MARK: - 工具

    private func callOnService(client: CDPClient, objectId: String, fn: String, arguments: [Any] = [], awaitPromise: Bool) async throws -> Any? {
        let args = arguments.map { ["value": $0] }
        let inner = Self.unwrap(try await client.send(method: "Runtime.callFunctionOn", params: [
            "objectId": objectId,
            "functionDeclaration": fn,
            "arguments": args,
            "returnByValue": true,
            "awaitPromise": awaitPromise,
        ]))
        if let exception = inner["exceptionDetails"] as? [String: Any] {
            let detail = (exception["exception"] as? [String: Any])?["description"] as? String
                ?? exception["text"] as? String
                ?? "无详情"
            let firstLine = detail.split(separator: "\n").first.map(String.init) ?? detail
            NSLog("[SessionSync] 会话服务调用异常（%@）：%@", String(fn.prefix(40)), String(detail.prefix(600)))
            throw NativeAuthError.evalFailed("会话服务调用被拒绝：\(String(firstLine.prefix(140)))")
        }
        guard let resultObj = inner["result"] as? [String: Any] else { return nil }
        return resultObj["value"]
    }

    private static func unwrap(_ msg: [String: Any]) -> [String: Any] {
        msg["result"] as? [String: Any] ?? msg
    }
}
