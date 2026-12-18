import Foundation

/// 管理记录页三份数据（运行日志、删除记录、不再选）的离线同步与 ETag 条件缓存，
/// 从 `RemoteSession` 中解耦，避免网络会话文件承担条件缓存和落盘细节。
@MainActor
final class RecordsCache {
    private var cachedMacID: String?
    private var logETag: String?
    private var cachedLog: [String]?
    private var deletionsETag: String?
    private var cachedDeletions: DeletionList?
    private var excludedETag: String?
    private var cachedExcluded: [ExcludedItem]?

    private func ensureMac(_ macID: String) {
        guard cachedMacID != macID else { return }
        cachedMacID = macID
        logETag = nil
        cachedLog = nil
        deletionsETag = nil
        cachedDeletions = nil
        excludedETag = nil
        cachedExcluded = nil
    }

    /// 连上电脑时把记录页的三份数据各存一份到手机，断线时记录页显示的就是这一份。
    /// 三路都带上次的 ETag，服务端未变时返回 304，不重传也不重复落盘。
    func refresh(macID: String, client: APIClient) async {
        ensureMac(macID)
        let lTag = logETag
        let dTag = deletionsETag
        let eTag = excludedETag
        async let log: (lines: [String], etag: String?)?? = try? client.log(ifNoneMatch: lTag)
        async let deletions: (list: DeletionList, etag: String?)?? = try? client.deletions(ifNoneMatch: dTag)
        async let excluded: (items: [ExcludedItem], etag: String?)?? = try? client.excluded(ifNoneMatch: eTag)
        if let res = await log, let (v, newETag) = res, cachedMacID == macID {
            logETag = newETag
            cachedLog = v
            OfflineStore.shared.saveRecord(macID, .log, v)
        }
        if let res = await deletions, let (v, newETag) = res, cachedMacID == macID {
            deletionsETag = newETag
            cachedDeletions = v
            OfflineStore.shared.saveRecord(macID, .deletions, v)
        }
        if let res = await excluded, let (v, newETag) = res, cachedMacID == macID {
            excludedETag = newETag
            cachedExcluded = v
            OfflineStore.shared.saveRecord(macID, .excluded, v)
        }
    }

    /// 拉取运行日志：命中服务端 ETag（304）时直接复用本地缓存。
    func fetchLog(macID: String, client: APIClient) async throws -> [String] {
        ensureMac(macID)
        if let res = try await client.log(ifNoneMatch: logETag) {
            logETag = res.etag
            cachedLog = res.lines
            OfflineStore.shared.saveRecord(macID, .log, res.lines)
            return res.lines
        }
        if let cached = cachedLog { return cached }
        if let disk: OfflineStore.Cached<[String]> = await OfflineStore.shared.loadRecord(macID, .log) {
            cachedLog = disk.value
            return disk.value
        }
        logETag = nil
        let res = try await client.log(ifNoneMatch: nil)
        guard let res else { return try await client.log() }
        logETag = res.etag
        cachedLog = res.lines
        OfflineStore.shared.saveRecord(macID, .log, res.lines)
        return res.lines
    }

    /// 拉取删除记录：命中服务端 ETag（304）时直接复用本地缓存，避免重复传整份日志。
    func fetchDeletions(macID: String, client: APIClient) async throws -> DeletionList {
        ensureMac(macID)
        if let res = try await client.deletions(ifNoneMatch: deletionsETag) {
            deletionsETag = res.etag
            cachedDeletions = res.list
            OfflineStore.shared.saveRecord(macID, .deletions, res.list)
            return res.list
        }
        if let cached = cachedDeletions {
            return cached
        }
        if let disk: OfflineStore.Cached<DeletionList> = await OfflineStore.shared.loadRecord(macID, .deletions) {
            cachedDeletions = disk.value
            return disk.value
        }
        // ETag 命中但本地副本已不在，清掉 ETag 全量重拉一次
        deletionsETag = nil
        let res = try await client.deletions(ifNoneMatch: nil)
        guard let res else { return try await client.deletions() }
        deletionsETag = res.etag
        cachedDeletions = res.list
        OfflineStore.shared.saveRecord(macID, .deletions, res.list)
        return res.list
    }

    /// 拉取「不再选」名单：命中服务端 ETag（304）时直接复用本地缓存。
    func fetchExcluded(macID: String, client: APIClient) async throws -> [ExcludedItem] {
        ensureMac(macID)
        if let res = try await client.excluded(ifNoneMatch: excludedETag) {
            excludedETag = res.etag
            cachedExcluded = res.items
            OfflineStore.shared.saveRecord(macID, .excluded, res.items)
            return res.items
        }
        if let cached = cachedExcluded { return cached }
        if let disk: OfflineStore.Cached<[ExcludedItem]> = await OfflineStore.shared.loadRecord(macID, .excluded) {
            cachedExcluded = disk.value
            return disk.value
        }
        excludedETag = nil
        let res = try await client.excluded(ifNoneMatch: nil)
        guard let res else { return try await client.excluded() }
        excludedETag = res.etag
        cachedExcluded = res.items
        OfflineStore.shared.saveRecord(macID, .excluded, res.items)
        return res.items
    }
}
