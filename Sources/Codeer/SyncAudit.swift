import Foundation

/// 血缘审计 / 存量合并清理（`Codeer --sync-audit [--merge] [--dedupe] [--consolidate]`）
///
/// CodeBuddy 5.0 起：
/// - 会话元数据在 `~/.codebuddy/codebuddy.db`（catalog，按 user_id 隔离）
/// - 会话内容在 `~/.codebuddy/projects/<项目>/<conversationId>.jsonl`（全账号共用目录）
/// - IDE 不再写 `originalId`，血缘只由 Codeer 账本维护
///
/// 因此审计以账本为准：账本里同一 (目标账号, 源会话) 只会有一个副本，
/// 正常不会产生重复副本；这里的价值是核对两边消息集合、补合并、清掉指向丢失文件的记录。
enum SyncAudit {
    struct Ref {
        let uid: String
        let convId: String
        let jsonl: URL

        var projectDir: URL { jsonl.deletingLastPathComponent() }
    }

    struct Pair {
        let source: Ref
        let copy: Ref
        var sourceCount: Int
        var copyCount: Int
        var common: Int
        var uniqueSource: Int { sourceCount - common }
        var uniqueCopy: Int { copyCount - common }
        var crossed: Bool { uniqueSource > 0 && uniqueCopy > 0 }
        var behind: Bool { uniqueSource > 0 && uniqueCopy == 0 }
    }

    // MARK: - 路径

    static func configRoot() -> URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codebuddy")
    }
    static func projectsRoot() -> URL { configRoot().appendingPathComponent("projects") }
    static func fileHistoryRoot() -> URL { configRoot().appendingPathComponent("file-history") }
    static func workspaceSessionsRoot() -> URL {
        configRoot().appendingPathComponent("workspace/sessions")
    }
    static func trashRoot() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Codeer/trash")
    }

    // MARK: - 扫描

    /// conversationId → userId（catalog 是唯一权威来源）
    static func dbOwners() -> [String: String] {
        let db = configRoot().appendingPathComponent("codebuddy.db")
        guard FileManager.default.fileExists(atPath: db.path) else { return [:] }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = ["-readonly", "-separator", "|", db.path, "select id, user_id from conversations;"]
        let pipe = Pipe()
        process.standardOutput = pipe
        do { try process.run() } catch { return [:] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard let text = String(data: data, encoding: .utf8) else { return [:] }
        var map: [String: String] = [:]
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            map[String(parts[0])] = String(parts[1])
        }
        return map
    }

    /// 扫全部会话 jsonl（`projects/<项目>/<conversationId>.jsonl`）
    static func scan() -> [Ref] {
        let fm = FileManager.default
        let owners = dbOwners()
        guard let dirs = try? fm.contentsOfDirectory(
            at: projectsRoot(), includingPropertiesForKeys: [.isDirectoryKey]
        ) else { return [] }
        var refs: [Ref] = []
        for dir in dirs {
            guard (try? dir.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true,
                  let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { continue }
            for file in files where file.pathExtension == "jsonl" {
                let convId = file.deletingPathExtension().lastPathComponent
                refs.append(Ref(uid: owners[convId] ?? "", convId: convId, jsonl: file))
            }
        }
        return refs
    }

    /// 一条会话里的消息 id 集合（jsonl 每行一条消息）
    static func messageIds(_ url: URL) -> Set<String> {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        var ids = Set<String>()
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let id = obj["id"] as? String, !id.isEmpty else { continue }
            ids.insert(id)
        }
        return ids
    }

    /// 账本里的血缘对（源文件或副本文件缺失就不算）
    static func pairs() -> [Pair] {
        let refs = scan()
        var index: [String: Ref] = [:]
        for ref in refs { index["\(ref.uid)|\(ref.convId)"] = ref }

        var out: [Pair] = []
        for record in LineageStore.shared.allRecords() {
            guard let source = index["\(record.sourceUid)|\(record.sourceConvId)"],
                  let copy = index["\(record.targetUid)|\(record.copyConvId)"],
                  source.convId != copy.convId else { continue }
            let s = messageIds(source.jsonl)
            let c = messageIds(copy.jsonl)
            out.append(Pair(source: source, copy: copy, sourceCount: s.count, copyCount: c.count,
                            common: s.intersection(c).count))
        }
        return out
    }

    // MARK: - 主流程

    static func run(merge: Bool, dedupe: Bool, consolidate: Bool = false) async {
        let refs = scan()
        let records = LineageStore.shared.allRecords()
        print("扫到会话文件 \(refs.count) 个，账本记录 \(records.count) 条\n")

        var list = pairs()
        print("血缘对 \(list.count) 组\n")
        for index in list.indices {
            var pair = list[index]
            let flag: String
            if pair.crossed { flag = "交叉" }
            else if pair.behind { flag = "落后" }
            else if pair.uniqueCopy > 0 { flag = "领先" }
            else { flag = "一致" }
            print("[\(flag)] \(pair.source.uid.prefix(8))/\(pair.source.convId.prefix(8)) 源 \(pair.sourceCount) 条"
                  + "  ←→  \(pair.copy.uid.prefix(8))/\(pair.copy.convId.prefix(8)) 副本 \(pair.copyCount) 条"
                  + "（共有 \(pair.common)，仅源 \(pair.uniqueSource)，仅副本 \(pair.uniqueCopy)）")
            guard merge else { continue }
            do {
                let stats = try SessionSync.mergeJSONL(
                    source: pair.source.jsonl,
                    target: pair.copy.jsonl,
                    rebindOld: pair.source.convId,
                    rebindNew: pair.copy.convId
                )
                pair.copyCount = messageIds(pair.copy.jsonl).count
                pair.common = pair.sourceCount
                list[index] = pair
                print("        已合并 → 目标现 \(stats.result) 条（补写 \(stats.copiedFiles) 条消息）")
            } catch {
                print("        合并失败：\(error.localizedDescription)")
            }
        }

        if dedupe { await dropOrphans() }
        if consolidate { await consolidateLineage(refs) }
    }

    /// 账本指向的副本文件/记录丢失：清账（并删库记录）
    static func dropOrphans() async {
        let existing = Set(scan().map { "\($0.uid)|\($0.convId)" })
        let orphans = LineageStore.shared.allRecords().filter {
            !existing.contains("\($0.targetUid)|\($0.copyConvId)")
        }
        guard !orphans.isEmpty else {
            print("\n没有「账本有、文件没了」的孤儿副本")
            return
        }
        print("\n孤儿副本 \(orphans.count) 条（文件已不存在）：")
        for record in orphans {
            print("  \(record.targetUid.prefix(8))/\(record.copyConvId.prefix(8))")
            do {
                try await SessionSync.shared.deleteSessions(ids: [record.copyConvId], for: record.targetUid)
            } catch {
                print("    删除库记录失败：\(error.localizedDescription)")
            }
            LineageStore.shared.forgetCopy(copyConvId: record.copyConvId)
        }
    }

    /// 收敛：每个账号同一血缘只留最原始的那条，其余先合并内容再删除
    static func consolidateLineage(_ refs: [Ref]) async {
        var lineage: [String: String] = [:]
        for record in LineageStore.shared.allRecords() {
            lineage["\(record.targetUid)|\(record.copyConvId)"] = record.sourceConvId
        }
        var groups: [String: [Ref]] = [:]
        for ref in refs {
            var root = ref.convId
            var guardCount = 0
            while let parent = lineage["\(ref.uid)|\(root)"], parent != root, guardCount < 6 {
                root = parent
                guardCount += 1
            }
            groups["\(ref.uid)|\(root)", default: []].append(ref)
        }

        var mergedGroups = 0, deleted = 0
        for (key, group) in groups where group.count > 1 {
            let parts = key.split(separator: "|", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let uid = String(parts[0])
            let rootId = String(parts[1])
            let sorted = group.sorted { messageIds($0.jsonl).count > messageIds($1.jsonl).count }
            guard let keeper = group.first(where: { $0.convId == rootId }) ?? sorted.first else { continue }
            print("\n血缘收敛（\(uid.prefix(8))）：保留 \(keeper.convId.prefix(8))[\(messageIds(keeper.jsonl).count)条]")
            for extra in group where extra.convId != keeper.convId {
                do {
                    let stats = try SessionSync.mergeJSONL(
                        source: extra.jsonl, target: keeper.jsonl,
                        rebindOld: extra.convId, rebindNew: keeper.convId
                    )
                    print("  合并 \(extra.convId.prefix(8)) → 保留项现有 \(stats.result) 条")
                } catch {
                    print("  合并 \(extra.convId.prefix(8)) 失败：\(error.localizedDescription)")
                    continue
                }
                do {
                    try await SessionSync.shared.deleteSessions(ids: [extra.convId], for: uid)
                    moveToTrash(extra)
                    LineageStore.shared.forgetCopy(copyConvId: extra.convId)
                    deleted += 1
                    print("  已删除 \(extra.convId.prefix(8))")
                } catch {
                    print("  删除 \(extra.convId.prefix(8)) 失败：\(error.localizedDescription)")
                }
            }
            mergedGroups += 1
        }
        print("\n收敛完成：\(mergedGroups) 组，删除 \(deleted) 条")
    }

    // MARK: - 文件清理

    static func moveToTrash(_ ref: Ref) {
        let fm = FileManager.default
        let stamp = Int(Date().timeIntervalSince1970)
        let dest = trashRoot()
            .appendingPathComponent("\(stamp)-\(ref.uid.prefix(8))-\(ref.convId.prefix(8))", isDirectory: true)
        do {
            try fm.createDirectory(at: dest, withIntermediateDirectories: true)
            func move(_ src: URL, _ name: String) {
                guard fm.fileExists(atPath: src.path) else { return }
                try? fm.moveItem(at: src, to: dest.appendingPathComponent(name))
            }
            let dir = ref.projectDir
            move(dir.appendingPathComponent("\(ref.convId).jsonl"), "session.jsonl")
            move(dir.appendingPathComponent("\(ref.convId).file-rollback.ndjson"), "file-rollback.ndjson")
            move(dir.appendingPathComponent("\(ref.convId).meta.json"), "meta.json")
            move(dir.appendingPathComponent(ref.convId), "tool-results")
            move(fileHistoryRoot().appendingPathComponent(ref.convId), "file-history")
            move(workspaceSessionsRoot().appendingPathComponent(ref.convId), "workspace-session")
            print("    已移到 \(dest.path)")
        } catch {
            print("    移到 trash 失败：\(error.localizedDescription)")
        }
    }
}
