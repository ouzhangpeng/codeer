import Foundation

/// 同步血缘账本：记录「目标账号 + 源会话 → 副本会话」映射。
///
/// 不再只依赖 IDE 侧 `originalId`（实测 IDE 会把这个字段丢掉，血缘一断就会
/// 重复同步出一堆同名副本）。账本存在 `~/Library/Application Support/Codeer/lineage.json`，
/// 由 Codeer 自己维护。
final class LineageStore {
    struct Record: Codable {
        var targetUid: String
        var sourceUid: String
        var sourceConvId: String
        var copyConvId: String
        var updatedAt: Date
    }

    static let shared = LineageStore()

    private let lock = NSLock()
    private var records: [String: Record] = [:]   // key = targetUid|sourceConvId

    private var fileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Codeer/lineage.json")
    }

    private init() { load() }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let list = try? JSONDecoder().decode([Record].self, from: data) else { return }
        records = Dictionary(list.map { (key($0.targetUid, $0.sourceConvId), $0) }, uniquingKeysWith: { a, _ in a })
    }

    private func persist() {
        let list = records.values.sorted { $0.updatedAt > $1.updatedAt }
        guard let data = try? JSONEncoder().encode(list) else { return }
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: .atomic)
    }

    private func key(_ targetUid: String, _ sourceConvId: String) -> String {
        "\(targetUid)|\(sourceConvId)"
    }

    func copyConvId(targetUid: String, sourceConvId: String) -> String? {
        lock.withLock { records[key(targetUid, sourceConvId)]?.copyConvId }
    }

    func record(targetUid: String, sourceUid: String, sourceConvId: String, copyConvId: String) {
        lock.withLock {
            records[key(targetUid, sourceConvId)] = Record(
                targetUid: targetUid, sourceUid: sourceUid,
                sourceConvId: sourceConvId, copyConvId: copyConvId,
                updatedAt: Date()
            )
            persist()
        }
    }

    func forget(targetUid: String, sourceConvId: String) {
        lock.withLock {
            records.removeValue(forKey: key(targetUid, sourceConvId))
            persist()
        }
    }

    /// 副本被删除后清账（避免账本指向已删会话）
    func forgetCopy(copyConvId: String) {
        lock.withLock {
            let before = records.count
            records = records.filter { $0.value.copyConvId != copyConvId }
            if records.count != before { persist() }
        }
    }

    /// 所有副本的 conversationId（面板上标「副本」用）
    func copyIds() -> Set<String> {
        lock.withLock { Set(records.values.map { $0.copyConvId }) }
    }

    /// 某账号下所有副本（用于诊断）
    func records(targetUid: String) -> [Record] {
        lock.withLock { records.values.filter { $0.targetUid == targetUid } }
    }

    /// 全部血缘记录（审计/收敛用）
    func allRecords() -> [Record] {
        lock.withLock { Array(records.values) }
    }
}
