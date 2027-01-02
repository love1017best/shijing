import CryptoKit
import Foundation
import OSLog
import Security

enum APIError: LocalizedError {
    /// 令牌无效：没配对，或者在电脑上取消了配对
    case unauthorized(String)
    /// 自签名 TLS 证书指纹与配对记录不匹配
    case tlsFingerprintMismatch
    case server(status: Int, message: String)
    case badResponse

    var errorDescription: String? {
        switch self {
        case .unauthorized(let m): m
        case .tlsFingerprintMismatch: "电脑的安全证书与配对记录不符，请确认连接的是同一台 Mac，或重新配对后再试"
        case .server(_, let m): m
        case .badResponse: "电脑返回的内容无法解析，两边的拾景版本可能不一致"
        }
    }
}

/// 校验证书叶节点 SHA-256 指纹的 URLSession 代理（TOFU 钉扎）。
private final class TLSPinDelegate: NSObject, URLSessionDelegate, @unchecked Sendable {
    let expectedFingerprint: String
    private let lock = NSLock()
    private var lastMismatchAt: Date?

    init(expectedFingerprint: String) {
        self.expectedFingerprint = expectedFingerprint
    }

    func hadRecentMismatch(within seconds: TimeInterval = 5) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let at = lastMismatchAt else { return false }
        return Date().timeIntervalSince(at) <= seconds
    }

    private func recordMismatch() {
        lock.lock()
        lastMismatchAt = Date()
        lock.unlock()
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first else {
            recordMismatch()
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        let der = SecCertificateCopyData(leaf) as Data
        let digest = SHA256.hash(data: der)
        let fp = digest.map { String(format: "%02x", $0) }.joined()
        if fp == expectedFingerprint {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            recordMismatch()
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
}

/// 按证书指纹复用的 URLSession 连接池：HTTPS + HTTP/2 支持单连接多路复用，
/// 将 `image` 与 `prefetch` 合并共用 `media` 会话（保留 `control` 独立避免大文件流干扰控制与 SSE），减少额外 TLS 连接开销。
private final class TLSPinSessionPool: @unchecked Sendable {
    struct Entry {
        let delegate: TLSPinDelegate
        let control: URLSession
        let media: URLSession
    }

    static let shared = TLSPinSessionPool()
    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    func entry(for fingerprint: String, makeConfig: (Int) -> URLSessionConfiguration) -> Entry {
        lock.lock()
        defer { lock.unlock() }
        if let existing = entries[fingerprint] {
            return existing
        }
        let delegate = TLSPinDelegate(expectedFingerprint: fingerprint)
        let e = Entry(
            delegate: delegate,
            control: URLSession(configuration: makeConfig(4), delegate: delegate, delegateQueue: nil),
            media: URLSession(configuration: makeConfig(6), delegate: delegate, delegateQueue: nil)
        )
        entries[fingerprint] = e
        return e
    }

    /// 失效并移除连接池中的 URLSession，彻底丢弃后台挂起或网络抖动后残留的半开 HTTP/2 连接。
    func reset(fingerprint: String? = nil) {
        let stale: [Entry]
        lock.lock()
        if let fp = fingerprint {
            stale = entries.removeValue(forKey: fp).map { [$0] } ?? []
        } else {
            stale = Array(entries.values)
            entries.removeAll()
        }
        lock.unlock()
        for e in stale {
            e.control.invalidateAndCancel()
            e.media.invalidateAndCancel()
        }
    }
}

/// 明文 HTTP/1.1 的可重置 URLSession 连接池（control / image / prefetch 三条隔离防队头阻塞）。
private final class PlainSessionPool: @unchecked Sendable {
    struct Entry {
        let control: URLSession
        let image: URLSession
        let prefetch: URLSession
    }

    static let shared = PlainSessionPool()
    private let lock = NSLock()
    private var current: Entry?

    func entry(makeConfig: (Int) -> URLSessionConfiguration) -> Entry {
        lock.lock()
        defer { lock.unlock() }
        if let existing = current {
            return existing
        }
        let e = Entry(
            control: URLSession(configuration: makeConfig(6)),
            image: URLSession(configuration: makeConfig(6)),
            prefetch: URLSession(configuration: makeConfig(3))
        )
        current = e
        return e
    }

    func reset() {
        lock.lock()
        let stale = current
        current = nil
        lock.unlock()
        stale?.control.invalidateAndCancel()
        stale?.image.invalidateAndCancel()
        stale?.prefetch.invalidateAndCancel()
    }
}

/// SSE 建连首帧超时门闩：保证首帧到达与建连超时两个分支互斥，只生效一次。
private final class SSEConnectGate: @unchecked Sendable {
    private let lock = NSLock()
    private var settled = false

    func markReceived() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !settled else { return false }
        settled = true
        return true
    }

    func markTimedOut() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !settled else { return false }
        settled = true
        return true
    }
}

/// 桌面端局域网接口（desktop/remote.go）的客户端。
struct APIClient: Sendable {
    let base: URL
    let token: String?
    /// 非空时启用 HTTPS + HTTP/2，并严格校验服务端叶证书 SHA-256 指纹。
    let tlsFingerprint: String?

    init(address: MacAddress, token: String?, tlsFingerprint: String? = nil) throws {
        let fp = normalizeTLSFingerprint(tlsFingerprint)
        guard let url = address.baseURL(https: fp != nil) else { throw APIError.badResponse }
        base = url
        self.token = token
        self.tlsFingerprint = fp
    }

    private static func makeConfiguration(maxConnections: Int) -> URLSessionConfiguration {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 60 // 事件流每 25 秒有一次保活，留足余量不被误打断
        cfg.waitsForConnectivity = false
        cfg.httpMaximumConnectionsPerHost = maxConnections
        // 图片自己有磁盘缓存（ImageStore 的 images/），系统的 HTTP 缓存再存一份纯属重复：
        // 默认容量几十 MB 级，几百张 2732 宽的图根本装不下，命中率低还把磁盘占着。
        // 小组件一直是这样关的，App 也一起关掉；旧的缓存由 ShiJingApp 启动时清一次。
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        return cfg
    }

    /// 明文 HTTP/1.1 保持三条独立连接池防队头阻塞；HTTPS + HTTP/2 下 image / prefetch 复用同一条 media 会话。
    private var controlSession: URLSession {
        guard let fp = tlsFingerprint else {
            return PlainSessionPool.shared.entry(makeConfig: Self.makeConfiguration).control
        }
        return TLSPinSessionPool.shared.entry(for: fp, makeConfig: Self.makeConfiguration).control
    }

    private var imageSession: URLSession {
        guard let fp = tlsFingerprint else {
            return PlainSessionPool.shared.entry(makeConfig: Self.makeConfiguration).image
        }
        return TLSPinSessionPool.shared.entry(for: fp, makeConfig: Self.makeConfiguration).media
    }

    private var prefetchSession: URLSession {
        guard let fp = tlsFingerprint else {
            return PlainSessionPool.shared.entry(makeConfig: Self.makeConfiguration).prefetch
        }
        return TLSPinSessionPool.shared.entry(for: fp, makeConfig: Self.makeConfiguration).media
    }

    /// 失效并丢弃已有 URLSession 连接池，确保下一次请求建立全新的 TCP / TLS / HTTP2 连接。
    /// `tlsFingerprint` 为 nil 时清空全部 TLS 与明文连接池；否则仅清理对应指纹（或未启用 TLS 时的明文连接池）。
    static func resetConnections(tlsFingerprint: String? = nil) {
        if let fp = normalizeTLSFingerprint(tlsFingerprint) {
            TLSPinSessionPool.shared.reset(fingerprint: fp)
        } else {
            TLSPinSessionPool.shared.reset(fingerprint: nil)
            PlainSessionPool.shared.reset()
        }
    }

    private var pinDelegate: TLSPinDelegate? {
        guard let fp = tlsFingerprint else { return nil }
        return TLSPinSessionPool.shared.entry(for: fp, makeConfig: Self.makeConfiguration).delegate
    }

    /// 若本次传输错误由 TLS 指纹校验拒绝引起，转换为明确的 APIError.tlsFingerprintMismatch。
    private func mapTransportError(_ error: Error) -> Error {
        guard !Task.isCancelled, let delegate = pinDelegate else { return error }
        if let u = error as? URLError {
            switch u.code {
            case .cancelled, .serverCertificateUntrusted, .serverCertificateHasBadDate,
                 .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid,
                 .secureConnectionFailed:
                if delegate.hadRecentMismatch() {
                    return APIError.tlsFingerprintMismatch
                }
            default:
                break
            }
        }
        return error
    }

    /// 每次解码新建一个：JSONDecoder 不是为并发使用设计的，而请求、事件流、
    /// 小组件会同时在解不同的响应（事件流在轮询循环里、图片在并发任务里）。
    /// 建一个只要几微秒，比共享一个实例安全。
    private static func makeDecoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }

    private func request(_ method: String, _ path: String, body: [String: any Sendable]? = nil, timeout: TimeInterval = 15) -> URLRequest {
        var req = URLRequest(url: base.appending(path: path))
        req.httpMethod = method
        req.timeoutInterval = timeout
        if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return req
    }

    private static let logger = Logger(subsystem: "com.love1017best.shijing", category: "APIClient")

    private func send<T: Decodable>(_ req: URLRequest, as: T.Type) async throws -> T {
        let data: Data
        let resp: URLResponse
        do {
            (data, resp) = try await controlSession.data(for: req)
        } catch {
            throw mapTransportError(error)
        }
        try Self.check(resp, data: data)
        do {
            return try Self.makeDecoder().decode(T.self, from: data)
        } catch {
            Self.logger.error("解码失败 \(req.httpMethod ?? "GET", privacy: .public) \(req.url?.path ?? "", privacy: .public) -> \(String(describing: T.self), privacy: .public): \(String(describing: error), privacy: .public)")
            throw APIError.badResponse
        }
    }

    private static func check(_ resp: URLResponse, data: Data?) throws {
        guard let http = resp as? HTTPURLResponse else { throw APIError.badResponse }
        guard (200..<300).contains(http.statusCode) else {
            var msg = "电脑返回错误 \(http.statusCode)"
            if let data, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let e = obj["error"] as? String {
                msg = e
            }
            if http.statusCode == 401 { throw APIError.unauthorized(msg) }
            throw APIError.server(status: http.statusCode, message: msg)
        }
    }

    // MARK: 接口

    func info(timeout: TimeInterval = 6) async throws -> ServerInfo {
        try await send(request("GET", "api/info", timeout: timeout), as: ServerInfo.self)
    }

    /// 请求配对：电脑上会弹出 6 位配对码。id 是这台设备的固定标识（两台都叫「iPhone」时靠它分开）。
    func pairStart(device: String, id: String? = nil) async throws {
        struct R: Decodable { var expiresIn: Int }
        var body: [String: any Sendable] = ["device": device]
        if let id, !id.isEmpty { body["id"] = id }
        _ = try await send(request("POST", "api/pair/start", body: body), as: R.self)
    }

    /// 输入配对码，成功时返回令牌、电脑名、本机标识和 TLS 证书指纹。扫码配对时带上自己的设备名和标识（电脑那边的请求是它自己
    /// 发起的，不知道是哪台手机扫的）。
    func pairFinish(code: String, device: String? = nil, id: String? = nil) async throws -> (token: String, name: String, serverId: String?, tlsFp: String?) {
        struct R: Decodable { var token: String; var name: String; var serverId: String?; var tlsFp: String? }
        var body: [String: any Sendable] = ["code": code]
        if let device, !device.isEmpty { body["device"] = device }
        if let id, !id.isEmpty { body["id"] = id }
        let r = try await send(request("POST", "api/pair/finish", body: body), as: R.self)
        return (r.token, r.name, r.serverId, normalizeTLSFingerprint(r.tlsFp))
    }

    func state(timeout: TimeInterval = 15) async throws -> RemoteState {
        try await send(request("GET", "api/state", timeout: timeout), as: RemoteState.self)
    }

    /// 换一批。deleteOriginals 为 false 时这次只模拟筛选。
    func run(deleteOriginals: Bool) async throws -> RemoteState {
        try await send(request("POST", "api/run", body: ["delete": deleteOriginals], timeout: 20), as: RemoteState.self)
    }

    func stop() async throws -> RemoteState {
        try await send(request("POST", "api/stop", body: [:]), as: RemoteState.self)
    }

    // MARK: 壁纸（第 2 期）

    func wallpapers(timeout: TimeInterval = 15) async throws -> WallpaperList {
        try await send(request("GET", "api/wallpapers", timeout: timeout), as: WallpaperList.self)
    }

    /// 一张壁纸的 JPEG：缩略图或大图。小组件会传一个更短的超时（见 TimelineMaker 的时间预算）。
    /// `prefetch` 为 true 时使用独立的后台预取连接池，不挤占前台看图和控制请求。
    func imageData(_ name: String, kind: ImageKind, timeout: TimeInterval? = nil, prefetch: Bool = false) async throws -> Data {
        let req = request("GET", "api/wallpapers/\(name)/\(kind.rawValue)", timeout: timeout ?? (kind.isLarge ? 30 : 15))
        let session = prefetch ? prefetchSession : imageSession
        let data: Data
        let resp: URLResponse
        do {
            (data, resp) = try await session.data(for: req)
        } catch {
            throw mapTransportError(error)
        }
        try Self.check(resp, data: data)
        return data
    }

    /// 移出壁纸文件夹（原图不动）；exclude 时还让以后的采样跳过这张原图。
    func removeWallpaper(_ name: String, exclude: Bool) async throws -> RemoteState {
        try await send(request("POST", "api/wallpapers/\(name)/remove", body: ["exclude": exclude]), as: RemoteState.self)
    }

    /// 删除图库里的原图（不可撤销，记进删除记录），同时移出壁纸文件夹。
    /// 桌面端删除远程挂载目录原图最多等待 5 秒后转队列，这里留足 20 秒超时避免慢速网络误判超时。
    func deleteOriginal(_ name: String) async throws -> RemoteState {
        try await send(request("POST", "api/wallpapers/\(name)/delete", body: [:], timeout: 20), as: RemoteState.self)
    }

    // MARK: 设置、日志、记录（第 3 期）

    /// 改常用设置：只传要改的字段（键名同 RemoteSettings 的蛇形命名）。
    func updateSettings(_ changes: [String: any Sendable]) async throws -> RemoteState {
        try await send(request("POST", "api/settings", body: changes), as: RemoteState.self)
    }

    /// 切换配置方案（场景预设）；run 为 true 时切换后立即换一批，deleteOriginals 控制是否删除不合格原图。
    func switchProfile(_ name: String, run: Bool = false, deleteOriginals: Bool = false) async throws -> RemoteState {
        let body: [String: any Sendable] = ["name": name, "run": run, "delete": deleteOriginals]
        return try await send(request("POST", "api/profiles/switch", body: body, timeout: run ? 20 : 15), as: RemoteState.self)
    }

    private struct LogR: Decodable { var lines: [String] }

    /// 电脑上的运行日志（最近 400 行）。
    func log() async throws -> [String] {
        try await send(request("GET", "api/log"), as: LogR.self).lines
    }

    /// 条件获取运行日志：服务端日志未变时返回 304（结果为 nil）。
    func log(ifNoneMatch etag: String?) async throws -> (lines: [String], etag: String?)? {
        guard let res = try await sendConditional("api/log", ifNoneMatch: etag, as: LogR.self) else {
            return nil
        }
        return (res.value.lines, res.etag)
    }

    /// 撤销最近一次移出（和电脑上 ⌘Z 是同一个撤销栈）。
    func undo() async throws -> RemoteState {
        try await send(request("POST", "api/undo", body: [:]), as: RemoteState.self)
    }

    private struct ExcludedR: Decodable { var items: [ExcludedItem] }

    func excluded() async throws -> [ExcludedItem] {
        try await send(request("GET", "api/excluded"), as: ExcludedR.self).items
    }

    /// 条件获取「不再选」名单：服务端未变时返回 304（结果为 nil）。
    func excluded(ifNoneMatch etag: String?) async throws -> (items: [ExcludedItem], etag: String?)? {
        guard let res = try await sendConditional("api/excluded", ifNoneMatch: etag, as: ExcludedR.self) else {
            return nil
        }
        return (res.value.items, res.etag)
    }

    /// 从「不再选」名单里拿掉：paths 为 nil 时全部恢复。返回剩下的名单。
    func restoreExcluded(_ paths: [String]?) async throws -> [ExcludedItem] {
        let body: [String: any Sendable] = paths.map { ["paths": $0] } ?? ["all": true]
        return try await send(request("POST", "api/excluded/restore", body: body), as: ExcludedR.self).items
    }

    /// 加进「不再选」名单：手机离线时点的「不再选它」连上以后补上，不需要那张壁纸还在这一批里。
    func addExcluded(_ paths: [String]) async throws -> [ExcludedItem] {
        try await send(request("POST", "api/excluded/add", body: ["paths": paths]), as: ExcludedR.self).items
    }

    /// 取消电脑上排队的删除原图：path 为 nil 时全部取消。返回取消后的状态。
    func cancelPending(_ path: String?) async throws -> RemoteState {
        let body: [String: any Sendable] = path.map { ["path": $0] } ?? ["all": true]
        return try await send(request("POST", "api/pending/cancel", body: body), as: RemoteState.self)
    }

    /// 让电脑重新检查每个图库目录能不能访问（结果随状态推过来）。
    func checkMounts() async throws -> RemoteState {
        try await send(request("POST", "api/mounts/check", body: [:]), as: RemoteState.self)
    }

    func deletions() async throws -> DeletionList {
        try await send(request("GET", "api/deletions"), as: DeletionList.self)
    }

    /// 条件获取删除记录：传入上次的 ETag，服务端日志未变时返回 304（结果为 nil）。
    func deletions(ifNoneMatch etag: String?) async throws -> (list: DeletionList, etag: String?)? {
        guard let res = try await sendConditional("api/deletions", ifNoneMatch: etag, as: DeletionList.self) else {
            return nil
        }
        return (res.value, res.etag)
    }

    /// 通用条件 GET：传入上次的 ETag，命中 304 返回 nil，否则解码并返回新的 ETag。
    private func sendConditional<T: Decodable>(
        _ path: String,
        ifNoneMatch etag: String?,
        as type: T.Type
    ) async throws -> (value: T, etag: String?)? {
        var req = request("GET", path)
        if let etag, !etag.isEmpty {
            req.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }
        let data: Data
        let resp: URLResponse
        do {
            (data, resp) = try await controlSession.data(for: req)
        } catch {
            throw mapTransportError(error)
        }
        if let http = resp as? HTTPURLResponse, http.statusCode == 304 {
            return nil
        }
        try Self.check(resp, data: data)
        do {
            let value = try Self.makeDecoder().decode(T.self, from: data)
            let newETag = (resp as? HTTPURLResponse)?.value(forHTTPHeaderField: "ETag")
            return (value, newETag)
        } catch {
            Self.logger.error("解码失败 GET \(path, privacy: .public): \(String(describing: error), privacy: .public)")
            throw APIError.badResponse
        }
    }

    /// 下载壁纸的原文件到临时目录（文件名不变），分享 / 存相册用。
    /// 超时按「多久没收到数据」算（URLSession 的 request timeout 就是这个意思），
    /// 所以 30 秒够传几十 MB；连不上电脑时也只要等这么久，不用原来的 120 秒（点一下干等两分钟）。
    func downloadOriginal(_ name: String, prefetch: Bool = false) async throws -> URL {
        let req = request("GET", "api/wallpapers/\(name)/original", timeout: 30)
        let session = prefetch ? prefetchSession : imageSession
        let tmp: URL
        let resp: URLResponse
        do {
            (tmp, resp) = try await session.download(for: req)
        } catch {
            throw mapTransportError(error)
        }
        // 只有文件很小（多半是错误响应的文字）时才读进内存——原图有几十 MB，不能整份读
        let attrs = try? FileManager.default.attributesOfItem(atPath: tmp.path)
        let size = (attrs?[.size] as? NSNumber)?.intValue ?? Int.max
        let body = size < 4096 ? (try? Data(contentsOf: tmp)) : nil
        do {
            try Self.check(resp, data: body)
        } catch {
            try? FileManager.default.removeItem(at: tmp) // 失败了别把临时文件留在磁盘上
            throw error
        }
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "originals", directoryHint: .isDirectory)
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dst = dir.appending(path: name)
        try FileManager.default.moveItem(at: tmp, to: dst)
        return dst
    }

    /// 状态事件流（SSE）：连上先收到一次当前状态，之后状态变了就收到一次。
    /// `connectTimeout` 限制建连到收到首帧状态的时间（默认 10 秒），避免半开连接干等 60 秒流读超时；
    /// 收到首帧后即取消首帧定时器，后续由 60 秒空闲超时匹配服务端 25 秒保活。
    func events(connectTimeout: TimeInterval = 10) -> AsyncThrowingStream<RemoteState, Error> {
        let req = request("GET", "api/events", timeout: 60)
        let session = controlSession
        let client = self
        return AsyncThrowingStream { continuation in
            let gate = SSEConnectGate()
            let task = Task {
                let connectTimer: Task<Void, Never>? = connectTimeout > 0 ? Task {
                    try? await Task.sleep(for: .seconds(connectTimeout))
                    guard !Task.isCancelled else { return }
                    if gate.markTimedOut() {
                        continuation.finish(throwing: URLError(.timedOut))
                    }
                } : nil
                defer { connectTimer?.cancel() }
                do {
                    let bytes: URLSession.AsyncBytes
                    let resp: URLResponse
                    do {
                        (bytes, resp) = try await session.bytes(for: req)
                    } catch {
                        throw client.mapTransportError(error)
                    }
                    if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                        var errData = Data()
                        errData.reserveCapacity(512)
                        for try await b in bytes {
                            errData.append(b)
                            if errData.count >= 4096 { break }
                        }
                        Self.logger.error("SSE 连接失败 status=\(http.statusCode) body=\(String(decoding: errData, as: UTF8.self), privacy: .public)")
                        try Self.check(resp, data: errData)
                    } else {
                        try Self.check(resp, data: nil)
                    }
                    let decoder = Self.makeDecoder()
                    for try await line in bytes.lines {
                        guard line.hasPrefix("data: ") else { continue } // 「: ping」保活行
                        let json = Data(line.dropFirst(6).utf8)
                        do {
                            let s = try decoder.decode(RemoteState.self, from: json)
                            if gate.markReceived() {
                                connectTimer?.cancel()
                            }
                            continuation.yield(s)
                        } catch {
                            Self.logger.error("SSE 状态帧解码失败: \(String(describing: error), privacy: .public)")
                            throw APIError.badResponse
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
