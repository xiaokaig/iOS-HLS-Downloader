import Foundation
import CryptoKit

/// m3u8 分片的磁盘缓存。
///
/// 播放列表被重写成本地地址后，AVPlayer 的每个分片请求都先落到这里：
/// 命中就直接发盘上的文件，未命中才拉远端、写盘再回传。
/// 目的只有一个——拖动到已经缓存过的位置不再等网络。
final class HLSSegmentCache: @unchecked Sendable {
    static let shared = HLSSegmentCache()

    private let lock = NSLock()
    /// key -> 远端地址和请求头。只在本次运行内有效，播放列表每次都会重新代理。
    private var remotes: [String: (url: URL, headers: [String: String])] = [:]
    /// 同一个分片被并发请求时只下一条，其余等这条的结果。
    private var inFlight: [String: [(Result<URL, Error>) -> Void]] = [:]
    /// 播放列表里的顺序，key -> 它后面的若干个 key。倍速时用来提前拉。
    private var following: [String: [String]] = [:]
    /// 当前这集的分片时间轴：key 对应它在整集里的起止秒数。
    private struct TimelineEntry {
        let key: String
        let start: Double
        let end: Double
    }
    private var timeline: [TimelineEntry] = []
    /// 已经落盘的分片 key，用来在进度条上画「已缓存」区间。
    private var cachedKeys: Set<String> = []
    /// 整集补齐任务的代次：换集或清空时自增，旧任务看到号码变了就自己退出。
    private var fillGeneration = 0
    /// key 在播放列表里的下标，用来判断「播放点在哪」，补齐从哪儿开始。
    private var indices: [String: Int] = [:]
    /// 最近一次被请求（或预取）的分片下标，就等于播放点的位置。
    private var playheadIndex = 0

    private let io = DispatchQueue(label: "app.hls.segcache.io", qos: .utility)
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 120
        config.httpMaximumConnectionsPerHost = 10
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()

    // MARK: - 设置

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: "hlsStreamCacheEnabled") as? Bool ?? true
    }

    /// 上限，单位 MB；0 表示不限制。
    static var limitMB: Int {
        UserDefaults.standard.object(forKey: "hlsStreamCacheLimitMB") as? Int ?? 2048
    }

    static var limitBytes: Int64 {
        let mb = limitMB
        return mb <= 0 ? 0 : Int64(mb) * 1024 * 1024
    }

    static var rootDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("HLSStreamCache", isDirectory: true)
    }

    // MARK: - 注册与查询

    /// 把远端地址登记成一个短 key，播放列表里只写这个 key。
    func register(remote: URL, headers: [String: String]) -> String {
        let key = Self.key(for: remote)
        lock.lock()
        remotes[key] = (remote, headers)
        lock.unlock()
        return key
    }

    func remote(for key: String) -> URL? {
        lock.lock()
        defer { lock.unlock() }
        return remotes[key]?.url
    }

    func headers(for key: String) -> [String: String] {
        lock.lock()
        defer { lock.unlock() }
        return remotes[key]?.headers ?? [:]
    }

    /// 代理播放列表时登记分片顺序和每片时长，供 prefetch 与进度条「已缓存」区间使用。
    func registerSequence(_ keys: [String], durations: [Double] = []) {
        guard keys.count > 1 else { return }
        var cumulative = 0.0
        var entries: [TimelineEntry] = []
        entries.reserveCapacity(keys.count)
        for (index, key) in keys.enumerated() {
            let duration = index < durations.count && durations[index] > 0 ? durations[index] : 6
            entries.append(TimelineEntry(key: key, start: cumulative, end: cumulative + duration))
            cumulative += duration
        }
        var indexMap: [String: Int] = [:]
        indexMap.reserveCapacity(keys.count)
        for (index, key) in keys.enumerated() { indexMap[key] = index }
        lock.lock()
        fillGeneration += 1
        indices = indexMap
        playheadIndex = 0
        timeline = entries
        for (index, key) in keys.enumerated() where index + 1 < keys.count {
            following[key] = Array(keys[(index + 1)...].prefix(6))
        }
        lock.unlock()
    }

    /// 整集补齐：从播放点往后把剩下的分片一个个拉下来，直到下满缓存上限或换集。
    ///
    /// 第一版是从第 0 片顺次下的，结果是「进度条上看不见缓存」——用户往往从第 10 分钟
    /// 续播，而补齐还在补前 10 分钟的内容，全被已播的白色进度盖住了。
    /// 现在按播放点游标定位，先补前方，前方补完再回头补前面的空白。
    func fillEpisode(_ keys: [String]) {
        guard Self.isEnabled, keys.count > 1 else { return }
        lock.lock()
        let generation = fillGeneration
        lock.unlock()
        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            // 先让播放把开头几片拿到手，再开始整集补齐，避免一上来抢带宽。
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            var sinceSizeCheck = 0
            var downloaded = 0
            while true {
                if Task.isCancelled { return }
                self.lock.lock()
                let currentGeneration = self.fillGeneration
                let snapshot = self.timeline
                let cached = self.cachedKeys
                let cursor = self.playheadIndex
                self.lock.unlock()
                // 换集了就停，别把上一集的下完。
                if currentGeneration != generation { return }
                if snapshot.isEmpty { return }
                guard let next = Self.nextKey(after: cursor, in: snapshot, cached: cached) else { return }
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    self.localFile(for: next) { _ in continuation.resume() }
                }
                downloaded += 1
                sinceSizeCheck += 1
                if sinceSizeCheck >= 20 {
                    sinceSizeCheck = 0
                    let limit = Self.limitBytes
                    if limit > 0, self.totalBytes() >= limit * 9 / 10 { return }
                    let count = downloaded
                    Task { @MainActor in
                        AppDiagnostics.shared.log("CACHE", "整集缓存已补 \(count) 片，当前约 \(self.totalBytes() / 1_048_576) MB")
                    }
                }
            }
        }
    }

    /// 挑下一个要补的分片：从播放点后第 4 片开始往后找，找到末尾再从头扫。
    private static func nextKey(
        after cursor: Int,
        in timeline: [TimelineEntry],
        cached: Set<String>
    ) -> String? {
        let count = timeline.count
        guard count > 0 else { return nil }
        let start = min(max(cursor + 4, 0), count - 1)
        for offset in 0..<count {
            let index = (start + offset) % count
            let key = timeline[index].key
            if !cached.contains(key) { return key }
        }
        return nil
    }

    /// 当前这集已经缓存在磁盘上的时间区间（连续分片合并成段）。
    func cachedTimeRanges() -> [ClosedRange<Double>] {
        lock.lock()
        let snapshot = timeline
        let cached = cachedKeys
        lock.unlock()
        var ranges: [ClosedRange<Double>] = []
        for entry in snapshot where cached.contains(entry.key) {
            if let last = ranges.last, abs(last.upperBound - entry.start) < 0.05 {
                ranges[ranges.count - 1] = last.lowerBound...entry.end
            } else {
                ranges.append(entry.start...entry.end)
            }
        }
        return ranges
    }

    /// AVPlayer 真的来要这一片了，就当播放点到了这里。
    /// 只有这条路能推进游标：补齐任务自己下载的分片不能算，否则它会一路跳过前几片、留下空洞。
    func noteServed(_ key: String) {
        lock.lock()
        if let index = indices[key], index > playheadIndex { playheadIndex = index }
        lock.unlock()
    }

    /// 倍速播放时 AVPlayer 要片的速度超过单条下载，提前把后几片拉下来才不卡缓冲。
    func prefetch(after key: String, count: Int = 10) {
        lock.lock()
        let next = Array((following[key] ?? []).prefix(max(1, count)))
        lock.unlock()
        for nextKey in next {
            if cachedFile(for: nextKey) != nil { continue }
            localFile(for: nextKey) { _ in }
        }
    }

    func cachedFile(for key: String) -> URL? {
        let url = fileURL(for: key)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        lock.lock()
        cachedKeys.insert(key)
        lock.unlock()
        touch(url)
        return url
    }

    func fileURL(for key: String) -> URL {
        // 按前两位分桶，避免一个目录塞几万个文件。
        Self.rootDirectory
            .appendingPathComponent(String(key.prefix(2)), isDirectory: true)
            .appendingPathComponent(key)
    }

    // MARK: - 取分片

    /// 命中返回本地文件；未命中就下载。同一个 key 并发只下一次。
    func localFile(for key: String, completion: @escaping (Result<URL, Error>) -> Void) {
        if let cached = cachedFile(for: key) {
            completion(.success(cached))
            return
        }
        lock.lock()
        if inFlight[key] != nil {
            inFlight[key]?.append(completion)
            lock.unlock()
            return
        }
        inFlight[key] = [completion]
        let headers = remotes[key]?.headers ?? [:]
        lock.unlock()

        guard let remote = remote(for: key) else {
            finish(key: key, result: .failure(CacheError.notRegistered))
            return
        }

        var request = URLRequest(url: remote)
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        session.dataTask(with: request) { [weak self] data, response, error in
            guard let self else { return }
            if let error {
                self.finish(key: key, result: .failure(error))
                return
            }
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                self.finish(key: key, result: .failure(CacheError.badStatus(http.statusCode)))
                return
            }
            guard let data, !data.isEmpty else {
                self.finish(key: key, result: .failure(CacheError.emptyBody))
                return
            }
            self.io.async {
                do {
                    let url = self.fileURL(for: key)
                    try FileManager.default.createDirectory(
                        at: url.deletingLastPathComponent(),
                        withIntermediateDirectories: true
                    )
                    // 先写临时文件再原子替换：写到一半被杀掉不会留下半截分片。
                    let temp = url.deletingLastPathComponent()
                        .appendingPathComponent(key + ".part")
                    try data.write(to: temp, options: .atomic)
                    if FileManager.default.fileExists(atPath: url.path) {
                        try? FileManager.default.removeItem(at: url)
                    }
                    try FileManager.default.moveItem(at: temp, to: url)
                    self.lock.lock()
                    self.cachedKeys.insert(key)
                    self.lock.unlock()
                    self.evictIfNeeded()
                    self.finish(key: key, result: .success(url))
                } catch {
                    self.finish(key: key, result: .failure(error))
                }
            }
        }.resume()
    }

    private func finish(key: String, result: Result<URL, Error>) {
        lock.lock()
        let waiters = inFlight.removeValue(forKey: key) ?? []
        lock.unlock()
        for waiter in waiters { waiter(result) }
    }

    // MARK: - 统计与清理

    func totalBytes() -> Int64 {
        guard let enumerator = FileManager.default.enumerator(
            at: Self.rootDirectory,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]
        ) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in enumerator {
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            if values?.isRegularFile == true {
                total += Int64(values?.fileSize ?? 0)
            }
        }
        return total
    }

    func clear() {
        lock.lock()
        remotes.removeAll()
        lock.unlock()
        try? FileManager.default.removeItem(at: Self.rootDirectory)
    }

    /// 超上限就按最近使用时间淘汰，一次清到 90%，避免每写一个分片都要算一遍。
    private func evictIfNeeded() {
        let limit = Self.limitBytes
        guard limit > 0 else { return }
        guard var files = cachedEntries() else { return }
        var total = files.reduce(Int64(0)) { $0 + $1.size }
        guard total > limit else { return }
        let target = Int64(Double(limit) * 0.9)
        files.sort { $0.modified < $1.modified }
        for file in files {
            guard total > target else { break }
            if (try? FileManager.default.removeItem(at: file.url)) != nil {
                lock.lock()
                cachedKeys.remove(file.url.lastPathComponent)
                lock.unlock()
            }
            total -= file.size
        }
    }

    private func cachedEntries() -> [(url: URL, size: Int64, modified: Date)]? {
        guard let enumerator = FileManager.default.enumerator(
            at: Self.rootDirectory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        ) else { return nil }
        var entries: [(url: URL, size: Int64, modified: Date)] = []
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(
                forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
            ), values.isRegularFile == true else { continue }
            entries.append((url, Int64(values.fileSize ?? 0), values.contentModificationDate ?? .distantPast))
        }
        return entries
    }

    /// LRU 的“使用”靠 mtime 记：命中时把时间刷新一下。
    private func touch(_ url: URL) {
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
    }

    // MARK: - 工具

    static func key(for url: URL) -> String {
        let digest = SHA256.hash(data: Data(url.absoluteString.utf8))
        return digest.map { String(format: "%02x", $0) }.joined().prefix(32).description
    }

    enum CacheError: LocalizedError {
        case notRegistered
        case badStatus(Int)
        case emptyBody

        var errorDescription: String? {
            switch self {
            case .notRegistered: return "分片没有登记远端地址"
            case .badStatus(let code): return "分片请求失败 HTTP \(code)"
            case .emptyBody: return "分片内容为空"
            }
        }
    }
}
