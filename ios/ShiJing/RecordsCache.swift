import Foundation

/// 管理记录页三份数据（运行日志、删除记录、不再选）的离线同步与 ETag 条件缓存，
/// 从 `RemoteSession` 中解耦，避免网络会话文件承担条件缓存和落盘细节。
@MainActor
final class RecordsCache {
    @MainActor
    private struct Slot<T: Codable & Sendable> {
        var etag: String?
        var value: T?

        mutating func clear() {
            etag = nil
            value = nil
        }

        mutating func store(_ newValue: T, etag newETag: String?, macID: String, kind: RecordsKind) {
            etag = newETag
            value = newValue
            OfflineStore.shared.saveRecord(macID, kind, newValue)
        }
    }

    private var cachedMacID: String?
    private var logSlot = Slot<[String]>()
    private var deletionsSlot = Slot<DeletionList>()
    private var excludedSlot = Slot<[ExcludedItem]>()

    private func ensureMac(_ macID: String) {
        guard cachedMacID != macID else { return }
        cachedMacID = macID
        logSlot.clear()
        deletionsSlot.clear()
        excludedSlot.clear()
    }

    /// 连上电脑时把记录页的三份数据各存一份到手机，断线时记录页显示的就是这一份。
    /// 三路都带上次的 ETag，服务端未变时返回 304，不重传也不重复落盘。
    func refresh(macID: String, client: APIClient) async {
        ensureMac(macID)
        let lTag = logSlot.etag
        let dTag = deletionsSlot.etag
        let eTag = excludedSlot.etag
        async let log: (lines: [String], etag: String?)?? = try? client.log(ifNoneMatch: lTag)
        async let deletions: (list: DeletionList, etag: String?)?? = try? client.deletions(ifNoneMatch: dTag)
        async let excluded: (items: [ExcludedItem], etag: String?)?? = try? client.excluded(ifNoneMatch: eTag)
        if let res = await log, let (v, newETag) = res, cachedMacID == macID {
            logSlot.store(v, etag: newETag, macID: macID, kind: .log)
        }
        if let res = await deletions, let (v, newETag) = res, cachedMacID == macID {
            deletionsSlot.store(v, etag: newETag, macID: macID, kind: .deletions)
        }
        if let res = await excluded, let (v, newETag) = res, cachedMacID == macID {
            excludedSlot.store(v, etag: newETag, macID: macID, kind: .excluded)
        }
    }

    /// 通用条件拉取：命中 304 依次复用内存/磁盘副本；本地副本已不在时清掉 ETag 全量重拉一次。
    private func fetch<T: Codable & Sendable>(
        _ slotPath: ReferenceWritableKeyPath<RecordsCache, Slot<T>>,
        macID: String,
        kind: RecordsKind,
        conditional: (String?) async throws -> (T, String?)?,
        full: () async throws -> T
    ) async throws -> T {
        ensureMac(macID)
        if let (val, newETag) = try await conditional(self[keyPath: slotPath].etag) {
            self[keyPath: slotPath].store(val, etag: newETag, macID: macID, kind: kind)
            return val
        }
        if let cached = self[keyPath: slotPath].value { return cached }
        if let disk: OfflineStore.Cached<T> = await OfflineStore.shared.loadRecord(macID, kind) {
            self[keyPath: slotPath].value = disk.value
            return disk.value
        }
        self[keyPath: slotPath].etag = nil
        if let (val, newETag) = try await conditional(nil) {
            self[keyPath: slotPath].store(val, etag: newETag, macID: macID, kind: kind)
            return val
        }
        return try await full()
    }

    /// 拉取运行日志：命中服务端 ETag（304）时直接复用本地缓存。
    func fetchLog(macID: String, client: APIClient) async throws -> [String] {
        try await fetch(\.logSlot, macID: macID, kind: .log,
                        conditional: { try await client.log(ifNoneMatch: $0).map { ($0.lines, $0.etag) } },
                        full: { try await client.log() })
    }

    /// 拉取删除记录：命中服务端 ETag（304）时直接复用本地缓存，避免重复传整份日志。
    func fetchDeletions(macID: String, client: APIClient) async throws -> DeletionList {
        try await fetch(\.deletionsSlot, macID: macID, kind: .deletions,
                        conditional: { try await client.deletions(ifNoneMatch: $0).map { ($0.list, $0.etag) } },
                        full: { try await client.deletions() })
    }

    /// 拉取「不再选」名单：命中服务端 ETag（304）时直接复用本地缓存。
    func fetchExcluded(macID: String, client: APIClient) async throws -> [ExcludedItem] {
        try await fetch(\.excludedSlot, macID: macID, kind: .excluded,
                        conditional: { try await client.excluded(ifNoneMatch: $0).map { ($0.items, $0.etag) } },
                        full: { try await client.excluded() })
    }
}
