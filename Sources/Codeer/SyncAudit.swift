import Foundation

/// 血缘审计 / 存量合并清理（`Codeer --sync-audit [--merge] [--dedupe]`）
///
/// 扫所有账号的会话目录，按项目级 index.json 里的 `originalId` 找出「源会话 ↔ 副本」对
/// （IDE 会给普通会话把 originalId 写成自己，这类要排除），比对两边消息集合：
/// - 仅源有新消息 → 副本落后（快进合并）
/// - 两边都有新消息 → 交叉/分叉（合并后两边内容都留，按时间排序）
/// - 仅副本有新消息 → 副本领先（无事可做）
///
/// `--merge` 对落后/交叉的对做消息级合并；
/// `--dedupe` 在合并后清掉「同账号同一血缘」的重复副本（保留消息最多的那条，
/// 其余走官方删除通道 + 目录移到 Codeer/trash，项目 index 里摘掉条目）。
enum SyncAudit {
    struct ConvRef {
        let uid: String
        let projectDir: URL
        var convDir: URL
        let convId: String
        let originalId: String?
    }

    struct Pair {
        let source: ConvRef
        let copy: ConvRef
        var sourceCount: Int
        var copyCount: Int
        var common: Int
        var uniqueSource: Int { sourceCount - common }
        var uniqueCopy: Int { copyCount - common }
        var crossed: Bool { uniqueSource > 0 && uniqueCopy > 0 }
        var behind: Bool { uniqueSource > 0 && uniqueCopy == 0 }
    }

    static func dataRoot() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/CodeBuddyExtension/Data")
    }

    static func trashRoot() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Codeer/trash")
    }

    static func messageIds(_ convDir: URL) -> Set<String> {
        guard let data = try? Data(contentsOf: convDir.appendingPathComponent("index.json")),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let msgs = obj["messages"] as? [[String: Any]] else { return [] }
        return Set(msgs.compactMap { $0["id"] as? String })
    }

    static func scan() -> [ConvRef] {
        let fm = FileManager.default
        guard let accounts = try? fm.contentsOfDirectory(at: dataRoot(), includingPropertiesForKeys: [.isDirectoryKey]) else { return [] }
        var refs: [ConvRef] = []
        for account in accounts {
            let uid = account.lastPathComponent
            guard uid.count > 20 else { continue }   // 跳过 default / Public
            let history = account.appendingPathComponent("CodeBuddyIDE/\(uid)/history")
            guard let projects = try? fm.contentsOfDirectory(at: history, includingPropertiesForKeys: [.isDirectoryKey]) else { continue }
            for project in projects {
                var lineage: [String: String] = [:]
                if let data = try? Data(contentsOf: project.appendingPathComponent("index.json")),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let convs = obj["conversations"] as? [[String: Any]] {
                    for c in convs {
                        guard let id = c["id"] as? String,
                              let oid = c["originalId"] as? String, !oid.isEmpty, oid != id else { continue }
                        lineage[id] = oid
                    }
                }
                guard let convDirs = try? fm.contentsOfDirectory(at: project, includingPropertiesForKeys: [.isDirectoryKey]) else { continue }
                for conv in convDirs where ((try? conv.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory) == true {
                    let id = conv.lastPathComponent
                    guard id.count > 20 else { continue }
                    refs.append(ConvRef(uid: uid, projectDir: project, convDir: conv, convId: id, originalId: lineage[id]))
                }
            }
        }
        return refs
    }

    static func pairs(_ refs: [ConvRef]) -> [Pair] {
        let byId = Dictionary(refs.map { ($0.convId, $0) }, uniquingKeysWith: { a, _ in a })
        var out: [Pair] = []
        for copy in refs {
            guard let oid = copy.originalId, let source = byId[oid], source.convId != copy.convId else { continue }
            let s = messageIds(source.convDir)
            let t = messageIds(copy.convDir)
            out.append(Pair(source: source, copy: copy, sourceCount: s.count, copyCount: t.count, common: s.intersection(t).count))
        }
        return out
    }

    static func run(merge: Bool, dedupe: Bool, consolidate: Bool = false) async {
        let refs = scan()
        var list = pairs(refs)
        print("扫到会话 \(refs.count) 条，血缘对 \(list.count) 组\n")
        guard !list.isEmpty else { return }
        var mergeTargets: [String: ConvRef] = [:]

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
            // 只要 --merge 就重跑一次：源没有新消息时这一步是「重排序」，可修复历史合并的顺序
            guard merge else { continue }
            do {
                let stats = try SessionSync.mergeConversation(
                    sourceDir: pair.source.convDir,
                    targetDir: pair.copy.convDir,
                    rebindOld: pair.source.convId,
                    rebindNew: pair.copy.convId
                )
                let merged = messageIds(pair.copy.convDir)
                pair.copyCount = merged.count
                pair.common = pair.sourceCount
                list[index] = pair
                mergeTargets[pair.copy.convId] = pair.copy
                print("        已合并 → 目标现 \(stats.result) 条（补写 \(stats.copiedFiles) 个文件）")
            } catch {
                print("        合并失败：\(error.localizedDescription)")
            }
        }

        // 同账号同一血缘多副本：保留消息最多的一条，其余删除
        var groups: [String: [ConvRef]] = [:]
        for ref in refs {
            guard let oid = ref.originalId else { continue }
            groups["\(ref.uid)|\(oid)", default: []].append(ref)
        }
        let dups = groups.filter { $0.value.count > 1 }
        if dups.isEmpty {
            print("\n没有「同账号同一血缘」的重复副本")
        } else {
            for (key, group) in dups {
                let uid = String(key.split(separator: "|")[0])
                let sorted = group.sorted { messageIds($0.convDir).count > messageIds($1.convDir).count }
                guard let keeper = sorted.first else { continue }
                let keeperIds = messageIds(keeper.convDir)
                print("\n同账号重复副本（\(uid.prefix(8))）：保留 \(keeper.convId.prefix(8))[\(keeperIds.count)条]")
                for extra in sorted.dropFirst() {
                    let extraIds = messageIds(extra.convDir)
                    let subset = extraIds.isSubset(of: keeperIds)
                    print("  待删 \(extra.convId.prefix(8))[\(extraIds.count)条]（\(subset ? "已完全包含" : "有 \(extraIds.subtracting(keeperIds).count) 条独有")）")
                    guard dedupe, subset else { continue }
                    do {
                        try await SessionSync.shared.deleteSessions(ids: [extra.convId])
                    } catch {
                        print("    删除失败（服务侧）：\(error.localizedDescription)")
                        continue
                    }
                    // 目录移到 trash，项目 index 里摘掉条目
                    moveToTrash(extra)
                    removeFromProjectIndex(extra)
                    print("    已删除")
                }
            }
        }
        if merge { print("\n合并 \(mergeTargets.count) 组") }
        if consolidate { await Self.consolidate(refs) }
    }

    /// 从会话库读 conversationId → originalId（含软删）；IDE 会丢字段，这里只是补充来源
    static func dbLineage() -> [String: String] {
        let db = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/CodeBuddy CN/codebuddy-sessions.vscdb")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = [
            "file:\(db.path)?mode=ro&immutable=1",
            "select json_extract(value,'$.conversationId')||'|'||ifnull(json_extract(value,'$.originalId'),'') from ItemTable where key like 'session:%';",
        ]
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
            let id = String(parts[0]), oid = String(parts[1])
            if !oid.isEmpty, oid != id { map[id] = oid }
        }
        return map
    }

    struct DbSession {
        let uid: String
        let convId: String
        let originalId: String?
    }

    /// 会话库里的全部会话（含软删），用于找「有记录没目录」的空壳副本
    static func dbSessions() -> [DbSession] {
        let db = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/CodeBuddy CN/codebuddy-sessions.vscdb")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = [
            "file:\(db.path)?mode=ro&immutable=1",
            "select ifnull(json_extract(value,'$.userId'),'')||'|'||ifnull(json_extract(value,'$.conversationId'),'')||'|'||ifnull(json_extract(value,'$.originalId'),'')||'|'||ifnull(json_extract(value,'$.deletedAt'),'') from ItemTable where key like 'session:%';",
        ]
        let pipe = Pipe()
        process.standardOutput = pipe
        do { try process.run() } catch { return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard let text = String(data: data, encoding: .utf8) else { return [] }
        var out: [DbSession] = []
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: "|", maxSplits: 3, omittingEmptySubsequences: false)
            guard parts.count == 4, String(parts[3]).isEmpty else { continue }   // 跳过软删
            let oid = String(parts[2])
            out.append(DbSession(uid: String(parts[0]), convId: String(parts[1]), originalId: oid.isEmpty ? nil : oid))
        }
        return out
    }

    /// 把会话按「血缘根」分组（同一原始会话在各账号下的所有副本算一组）
    static func groupedByRoot(_ refs: [ConvRef], lineage: [String: String]) -> [String: [ConvRef]] {
        var groups: [String: [ConvRef]] = [:]
        for ref in refs {
            var root = ref.convId
            var guardCount = 0
            while let parent = lineage[root], parent != root, guardCount < 6 {
                root = parent
                guardCount += 1
            }
            groups["\(ref.uid)|\(root)", default: []].append(ref)
        }
        return groups
    }

    /// 收敛：每个账号同一血缘只留一条（消息最多），其余先合并内容再删除
    static func consolidate(_ refs: [ConvRef]) async {
        var lineage = dbLineage()
        for ref in refs where ref.originalId != nil {
            lineage[ref.convId] = ref.originalId!
        }
        // 账本里的副本也要认（IDE 丢字段时唯一来源）
        for ref in refs {
            if let src = LineageStore.shared.records(targetUid: ref.uid).first(where: { $0.copyConvId == ref.convId }) {
                lineage[ref.convId] = src.sourceConvId
            }
        }

        let groups = groupedByRoot(refs, lineage: lineage)
        var mergedGroups = 0, deleted = 0
        for (key, group) in groups where group.count > 1 {
            let uid = String(key.split(separator: "|")[0])
            let root = String(key.split(separator: "|", maxSplits: 1)[1])
            // 原始会话（root 本体）永远保留；没有本体时保留消息最多的一条
            let sorted = group.sorted { messageIds($0.convDir).count > messageIds($1.convDir).count }
            let keeper = group.first(where: { $0.convId == root }) ?? sorted[0]
            let extras = group.filter { $0.convId != keeper.convId }
            print("\n血缘收敛（\(uid.prefix(8))）：保留 \(keeper.convId.prefix(8))[\(messageIds(keeper.convDir).count)条]")
            for extra in extras {
                let before = messageIds(extra.convDir).count
                do {
                    let stats = try SessionSync.mergeConversation(
                        sourceDir: extra.convDir, targetDir: keeper.convDir,
                        rebindOld: extra.convId, rebindNew: keeper.convId
                    )
                    print("  合并 \(extra.convId.prefix(8))[\(before)条] → 保留项现有 \(stats.result) 条")
                } catch {
                    print("  合并 \(extra.convId.prefix(8)) 失败：\(error.localizedDescription)")
                    continue
                }
                do {
                    try await SessionSync.shared.deleteSessions(ids: [extra.convId])
                    moveToTrash(extra)
                    removeFromProjectIndex(extra)
                    LineageStore.shared.forgetCopy(copyConvId: extra.convId)
                    deleted += 1
                    print("  已删除 \(extra.convId.prefix(8))")
                } catch {
                    print("  删除 \(extra.convId.prefix(8)) 失败：\(error.localizedDescription)")
                }
            }
            mergedGroups += 1
        }
        // 空壳副本：库里有记录（originalId 非空）但目录不存在——同步时源目录没找到留下的
        let existing = Set(refs.map { $0.convId })
        let orphans = dbSessions().filter { $0.originalId != nil && !existing.contains($0.convId) }
        if !orphans.isEmpty {
            print("\n空壳副本 \(orphans.count) 条（无历史目录）：")
            for orphan in orphans {
                print("  \(orphan.uid.prefix(8))/\(orphan.convId.prefix(8))")
                do {
                    try await SessionSync.shared.deleteSessions(ids: [orphan.convId])
                    LineageStore.shared.forgetCopy(copyConvId: orphan.convId)
                    deleted += 1
                } catch {
                    print("    删除失败：\(error.localizedDescription)")
                }
            }
        }
        print("\n收敛完成：\(mergedGroups) 组，删除 \(deleted) 条")
    }

    static func moveToTrash(_ ref: ConvRef) {
        let fm = FileManager.default
        let stamp = Int(Date().timeIntervalSince1970)
        let dest = trashRoot()
            .appendingPathComponent("\(stamp)-\(ref.uid.prefix(8))-\(ref.convId.prefix(8))", isDirectory: true)
        do {
            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: ref.convDir, to: dest)
            print("    已移到 \(dest.path)")
        } catch {
            print("    移到 trash 失败：\(error.localizedDescription)")
        }
    }

    static func removeFromProjectIndex(_ ref: ConvRef) {
        let url = ref.projectDir.appendingPathComponent("index.json")
        guard let data = try? Data(contentsOf: url),
              var obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              var convs = obj["conversations"] as? [[String: Any]] else { return }
        convs.removeAll { ($0["id"] as? String) == ref.convId }
        obj["conversations"] = convs
        guard let out = try? JSONSerialization.data(withJSONObject: obj) else { return }
        try? out.write(to: url, options: .atomic)
    }
}
