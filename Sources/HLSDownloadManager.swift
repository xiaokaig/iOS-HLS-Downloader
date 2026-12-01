import Foundation
import Combine
import CommonCrypto
import AVFoundation
import CryptoKit

enum HLSDownloadError: LocalizedError {
    case invalidResponse
    case httpStatus(Int)
    case unsupportedPlaylist
    case livePlaylist
    case unsupportedEncryption
    case invalidKey
    case invalidRange
    case emptyDownload

    var errorDescription: String? {
        switch self {
        case .invalidResponse: return "服务器返回了无效响应"
        case .httpStatus(let code): return "HTTP 请求失败：\(code)"
        case .unsupportedPlaylist: return "暂不支持该播放列表格式或加密方式"
        case .livePlaylist: return "当前版本仅支持已结束的点播列表（VOD）"
        case .unsupportedEncryption: return "仅支持 identity 格式的 AES-128-CBC；不支持 DRM 或 SAMPLE-AES"
        case .invalidKey: return "AES-128 密钥无效（应为 16 字节）"
        case .invalidRange: return "服务器未能提供请求的字节范围"
        case .emptyDownload: return "下载结果为空"
        }
    }
}

@MainActor
final class HLSDownloadManager: ObservableObject {
    @Published private(set) var progress: Double = 0
    @Published private(set) var status = "等待下载"
    @Published private(set) var outputURL: URL?
    @Published private(set) var isDownloading = false
    @Published private(set) var conversionWarning: String?

    private var keyCache: [URL: Data] = [:]
    private var lastTaskDirectory: URL?
    /// 本次下载保留分片的时长总和；广告被摘掉后 MP4 容器时长会虚长，用它来判定封装是否完整。
    private var expectedContentSeconds: Double?

    func inspectPlaylist(_ url: URL, cookies: [HTTPCookie] = []) async throws -> HLSInspection {
        status = "解析播放列表…"
        let fetched = try await fetchText(url, cookies: cookies)
        let parsed = try HLSParser.parse(fetched.text, baseURL: fetched.finalURL)
        return HLSInspection(
            variants: parsed.variants,
            segmentCount: parsed.segments.count,
            duration: parsed.segments.reduce(0) { $0 + $1.duration },
            isEndList: parsed.variants.isEmpty ? parsed.isEndList : true
        )
    }

    func variants(for url: URL, cookies: [HTTPCookie] = []) async throws -> [HLSVariant] {
        try await inspectPlaylist(url, cookies: cookies).variants
    }

    func start(url: URL, cookies: [HTTPCookie] = [], fileName: String? = nil, stripMarkedAds: Bool = true) async throws -> URL {
        guard !isDownloading else { throw HLSDownloadError.unsupportedPlaylist }
        isDownloading = true
        progress = 0
        outputURL = nil
        conversionWarning = nil
        keyCache.removeAll()
        status = "读取播放列表…"
        defer { isDownloading = false }

        var playlistURL = url
        var playlist: HLSPlaylist?
        for _ in 0..<4 {
            let fetched = try await fetchText(playlistURL, cookies: cookies)
            let parsed = try HLSParser.parse(fetched.text, baseURL: fetched.finalURL)
            if parsed.variants.isEmpty {
                playlist = parsed
                break
            }
            guard let best = parsed.variants.first else { throw HLSDownloadError.unsupportedPlaylist }
            playlistURL = best.url
            status = "选择清晰度：\(best.resolution ?? "自动")"
        }

        guard let mediaPlaylist = playlist else { throw HLSDownloadError.unsupportedPlaylist }
        guard mediaPlaylist.isEndList else { throw HLSDownloadError.livePlaylist }
        guard !mediaPlaylist.segments.isEmpty else { throw HLSParserError.emptyPlaylist }
        let markedAdCount = mediaPlaylist.segments.filter(\.isAd).count
        let downloadSegments = mediaPlaylist.segments.filter { !stripMarkedAds || !$0.isAd }
        guard !downloadSegments.isEmpty else { throw HLSDownloadError.emptyDownload }
        if stripMarkedAds && markedAdCount > 0 {
            status = "已识别 \(markedAdCount) 个广告分片，正在跳过…"
        }

        let hasMap = downloadSegments.contains { $0.map != nil }
        let ext = hasMap ? "mp4" : "ts"
        let safeBase = Self.safeFileName(fileName ?? url.deletingPathExtension().lastPathComponent)
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        var filename = "\(safeBase).\(ext)"
        var destination = documents.appendingPathComponent(filename)
        var suffix = 1
        while FileManager.default.fileExists(atPath: destination.path) {
            filename = "\(safeBase) (\(suffix)).\(ext)"
            destination = documents.appendingPathComponent(filename)
            suffix += 1
        }
        try? FileManager.default.removeItem(at: destination)
        guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
            throw HLSDownloadError.invalidResponse
        }
        let output = try FileHandle(forWritingTo: destination)
        var preserveDestination = false
        defer {
            try? output.close()
            if !preserveDestination { try? FileManager.default.removeItem(at: destination) }
        }

        let total = downloadSegments.count
        let taskDirectory = persistentTaskDirectory(for: playlistURL)
        lastTaskDirectory = taskDirectory
        try FileManager.default.createDirectory(at: taskDirectory, withIntermediateDirectories: true)
        var signatureLines: [String] = []
        signatureLines.reserveCapacity(downloadSegments.count)
        for segment in downloadSegments {
            let range: String
            if let byteRange = segment.byteRange {
                range = String(byteRange.offset) + ":" + String(byteRange.length)
            } else {
                range = "-"
            }

            let key: String
            if let encryption = segment.key {
                let keyURL = encryption.url?.absoluteString ?? "-"
                let iv = encryption.iv?.base64EncodedString() ?? "sequence-iv"
                key = encryption.method + ":" + keyURL + ":" + iv + ":" + encryption.keyFormat
            } else {
                key = "clear"
            }

            let map: String
            if let initialization = segment.map {
                let offset = initialization.byteRange?.offset ?? 0
                let length = initialization.byteRange?.length ?? 0
                map = initialization.url.absoluteString + ":" + String(offset) + ":" + String(length)
            } else {
                map = "-"
            }

            let line = String(segment.sequence) + "|" + segment.url.absoluteString + "|" + range + "|" + key + "|" + map
            signatureLines.append(line)
        }
        let signature = signatureLines.joined(separator: "\n")
        let signatureURL = taskDirectory.appendingPathComponent("playlist.signature")
        if let saved = try? String(contentsOf: signatureURL, encoding: String.Encoding.utf8), saved != signature {
            try? FileManager.default.removeItem(at: taskDirectory)
            try FileManager.default.createDirectory(at: taskDirectory, withIntermediateDirectories: true)
        }
        try signature.write(to: signatureURL, atomically: true, encoding: String.Encoding.utf8)

        status = "并发下载分片…"
        var completed = 0
        try await withThrowingTaskGroup(of: (Int, Int).self) { group in
            var nextIndex = 0
            let concurrency = 6
            while nextIndex < min(concurrency, total) {
                let index = nextIndex
                let segment = downloadSegments[index]
                group.addTask {
                    try await self.downloadSegmentToCache(
                        segment, index: index, directory: taskDirectory, cookies: cookies
                    )
                }
                nextIndex += 1
            }
            while let _ = try await group.next() {
                completed += 1
                self.progress = Double(completed) / Double(total) * 0.75
                if nextIndex < total {
                    let index = nextIndex
                    let segment = downloadSegments[index]
                    group.addTask {
                        try await self.downloadSegmentToCache(
                            segment, index: index, directory: taskDirectory, cookies: cookies
                        )
                    }
                    nextIndex += 1
                }
            }
        }

        status = "后台按顺序组装视频…"
        var lastMap: HLSMap?
        var discontinuityOffsets: [UInt64] = []
        // 逐片把 PTS 拉直：源站剪掉内容/我们摘掉广告后，正文的时间戳会凭空跳一大段，
        // 这种洞会让 VLC 封出「容器 189 秒、视频 82 秒」的坏 MP4。
        let timelineShaper = TSTimelineShaper()
        for (index, segment) in downloadSegments.enumerated() {
            try Task.checkCancellation()
            if let map = segment.map, map != lastMap {
                let mapTemp = try await fetchTemporaryFile(map.url, range: map.byteRange, cookies: cookies)
                defer { try? FileManager.default.removeItem(at: mapTemp.fileURL) }
                var mapKeyData: Data?
                if let key = segment.key {
                    guard key.method == "AES-128", key.keyFormat == "identity", key.iv != nil else {
                        throw HLSDownloadError.unsupportedEncryption
                    }
                    mapKeyData = try await fetchKey(key, cookies: cookies)
                }
                let mapIV = segment.key?.iv
                try await Task.detached(priority: .utility) {
                    if let mapKeyData, let mapIV {
                        let bytes = try Self.readDownloadedBytes(mapTemp, range: map.byteRange)
                        let clear = try Self.decryptAES128(bytes, key: mapKeyData, iv: mapIV)
                        try output.write(contentsOf: clear)
                    } else {
                        try Self.appendDownloadedFile(mapTemp, range: map.byteRange, to: output)
                    }
                }.value
                lastMap = map
            }
            let cached = cachedSegmentURL(index: index, directory: taskDirectory)
            let statusCode = (try? String(contentsOf: cachedStatusURL(index: index, directory: taskDirectory), encoding: .utf8))
                .flatMap(Int.init) ?? 200
            let item = (fileURL: cached, statusCode: statusCode)
            var segmentKeyData: Data?
            var segmentIV: Data?
            if let key = segment.key {
                guard key.method == "AES-128", key.keyFormat == "identity", key.url != nil else {
                    throw HLSDownloadError.unsupportedEncryption
                }
                segmentKeyData = try await fetchKey(key, cookies: cookies)
                segmentIV = key.iv ?? Self.sequenceIV(segment.sequence)
            }
            // 时间线已经被拉直，就不再把断点交给分段转封装，省一次全片重写。
            if !hasMap, index > 0, segment.startsDiscontinuity, timelineShaper.shiftedSegments == 0 {
                discontinuityOffsets.append(output.offsetInFile)
            }
            try await Task.detached(priority: .utility) {
                // 先拿到「落盘前的明文」，逐片检查内容，再一次性写出去：
                // 被拦截/签名过期时服务器常回 200 + 空内容或网页，这种片子拼进 TS
                // 只会让 AVFoundation 在后面报 Cannot Open，问题被拖到很远的地方。
                let clear: Data
                if let segmentKeyData, let segmentIV {
                    let encrypted = try Self.readDownloadedBytes(item, range: segment.byteRange)
                    clear = try Self.decryptAES128(encrypted, key: segmentKeyData, iv: segmentIV)
                } else {
                    clear = try Self.readDownloadedBytes(item, range: segment.byteRange)
                }
                let expectsTransportStream = !hasMap
                try Self.checkSegmentPayload(clear, sequence: segment.sequence, expectsTransportStream: expectsTransportStream)
                var payload = clear
                if expectsTransportStream {
                    _ = timelineShaper.shape(&payload, duration: segment.duration)
                }
                try output.write(contentsOf: payload)
            }.value
            progress = 0.75 + Double(index + 1) / Double(total) * 0.25
        }

        try output.synchronize()
        try output.close()
        if timelineShaper.shiftedSegments > 0 {
            await AppDiagnostics.shared.log("HLSRemux", "时间线拉直：\(timelineShaper.shiftedSegments) 个分片平移了 PTS（最后一次 \(String(format: "%.2f", timelineShaper.lastShiftSeconds)) 秒）")
        }
        let attributes = try FileManager.default.attributesOfItem(atPath: destination.path)
        guard ((attributes[FileAttributeKey.size] as? NSNumber)?.int64Value ?? 0) > 0 else {
            try? FileManager.default.removeItem(at: destination)
            throw HLSDownloadError.emptyDownload
        }

        var finalURL = destination
        if !hasMap {
            let hasDiscontinuity = mediaPlaylist.segments.contains(where: \.startsDiscontinuity)
            var breakText = ""
            if hasDiscontinuity {
                let leading = mediaPlaylist.segments.prefix { !$0.startsDiscontinuity }
                let seconds = leading.reduce(0) { $0 + $1.duration }
                if seconds > 0 { breakText = "（约 \(Self.timecode(seconds)) 处）" }
            }
            status = hasDiscontinuity
                ? "检测到 HLS 时间线断点\(breakText)，正在尝试 MP4 转封装并加强校验…"
                : "正在尝试 MP4 转封装…"
            expectedContentSeconds = downloadSegments.reduce(0.0) { $0 + max(0, $1.duration) }
            do {
                finalURL = try await remuxTransportStream(
                    destination,
                    discontinuityOffsets: discontinuityOffsets,
                    expectedSeconds: expectedContentSeconds
                )
            } catch {
                // 取消（后台时间到期、用户暂停）不是“转换失败”，往上抛让队列按暂停处理，
                // 否则用户看到的是一句假的“转换失败、已保留 TS”。
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                conversionWarning = "MP4 完整性验证/转换失败，已保留原始 TS 文件：\(Self.detail(of: error))"
            }
        }
        outputURL = finalURL
        preserveDestination = true
        // 转封装成功后是否保留中间产物 TS，交给「下载后删除源 TS」这个开关决定（默认删除）。
        // 以前是无条件删，用户想留一份原始 TS 就没机会。
        if finalURL != destination, finalURL.pathExtension.lowercased() == "mp4",
           destination.pathExtension.lowercased() == "ts" {
            let deleteSource = UserDefaults.standard.object(forKey: "hlsDeleteSourceAfterDownload") as? Bool ?? true
            if deleteSource {
                try? FileManager.default.removeItem(at: destination)
            } else {
                await AppDiagnostics.shared.log("HLSRemux", "转封装完成，按设置保留源 TS：\(destination.lastPathComponent)")
            }
        }
        try? FileManager.default.removeItem(at: taskDirectory)
        let adSummary = stripMarkedAds && markedAdCount > 0 ? "（已跳过 \(markedAdCount) 个广告分片）" : ""
        if finalURL.pathExtension.lowercased() == "mp4" {
            status = "下载完成（MP4）\(adSummary)"
        } else if conversionWarning?.contains("时间线断点") == true {
            status = "下载完成（TS，保留原始时间线）\(adSummary)"
        } else if conversionWarning != nil {
            status = "下载完成（TS，MP4 转换失败）\(adSummary)"
        } else {
            status = "下载完成（TS）\(adSummary)"
        }
        return finalURL
    }

    func packageExistingTransportStream(_ sourceURL: URL) async throws -> URL {
        guard sourceURL.pathExtension.lowercased() == "ts",
              FileManager.default.fileExists(atPath: sourceURL.path) else {
            throw HLSDownloadError.invalidResponse
        }
        expectedContentSeconds = nil
        let result = try await remuxTransportStream(sourceURL, discontinuityOffsets: [], expectedSeconds: nil)
        outputURL = result
        return result
    }

    func discardResumeCache() {
        if let directory = lastTaskDirectory {
            try? FileManager.default.removeItem(at: directory)
            lastTaskDirectory = nil
        }
    }

    private static func safeFileName(_ value: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/\\\\:?%*|\"<>")
            .union(.controlCharacters)
        let cleaned = value.components(separatedBy: forbidden).filter { !$0.isEmpty }.joined(separator: "_")
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        let shortened = String(cleaned.prefix(100))
        return shortened.isEmpty ? "Video" : shortened
    }

    private func persistentTaskDirectory(for url: URL) -> URL {
        let digest = SHA256.hash(data: Data(url.absoluteString.utf8))
            .map { String(format: "%02x", $0) }.joined()
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("HLSDownloadTasks", isDirectory: true)
        return root.appendingPathComponent(digest, isDirectory: true)
    }

    private func cachedSegmentURL(index: Int, directory: URL) -> URL {
        directory.appendingPathComponent(String(format: "segment-%06d.bin", index))
    }

    private func cachedStatusURL(index: Int, directory: URL) -> URL {
        directory.appendingPathComponent(String(format: "segment-%06d.status", index))
    }

    private func downloadSegmentToCache(
        _ segment: HLSSegment, index: Int, directory: URL, cookies: [HTTPCookie]
    ) async throws -> (Int, Int) {
        let destination = cachedSegmentURL(index: index, directory: directory)
        let statusFile = cachedStatusURL(index: index, directory: directory)
        if FileManager.default.fileExists(atPath: destination.path),
           let raw = try? String(contentsOf: statusFile, encoding: .utf8),
           let status = Int(raw),
           (200..<300).contains(status),
           let size = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?.int64Value,
           size > 0 {
            let validRange: Bool
            if let range = segment.byteRange {
                if status == 206 { validRange = size == range.length }
                else if status == 200 { validRange = size >= range.offset + range.length }
                else { validRange = false }
            } else { validRange = true }
            if validRange { return (index, status) }
        }
        try? FileManager.default.removeItem(at: destination)
        try? FileManager.default.removeItem(at: statusFile)

        var lastError: Error = HLSDownloadError.invalidResponse
        for attempt in 1...3 {
            try Task.checkCancellation()
            do {
                let temp = try await fetchTemporaryFile(segment.url, range: segment.byteRange, cookies: cookies)
                try? FileManager.default.removeItem(at: destination)
                try FileManager.default.moveItem(at: temp.fileURL, to: destination)
                try String(temp.statusCode).write(to: statusFile, atomically: true, encoding: .utf8)
                return (index, temp.statusCode)
            } catch {
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                lastError = error
                if attempt < 3 {
                    try await Task.sleep(for: .seconds(attempt))
                }
            }
        }
        throw lastError
    }

    private func remuxTransportStream(_ sourceURL: URL, discontinuityOffsets: [UInt64], expectedSeconds: Double?) async throws -> URL {
        var destination = sourceURL.deletingPathExtension().appendingPathExtension("mp4")
        if FileManager.default.fileExists(atPath: destination.path) {
            let stem = sourceURL.deletingPathExtension().lastPathComponent
            destination = sourceURL.deletingLastPathComponent().appendingPathComponent("\(stem)-\(UUID().uuidString.prefix(8)).mp4")
        }
        try? FileManager.default.removeItem(at: destination)
        do {
            let boundaries = Array(Set(discontinuityOffsets)).sorted()
            if boundaries.isEmpty {
                let asset = AVURLAsset(url: sourceURL)
                try await exportAssetToMP4(asset, destination: destination, expectedSeconds: expectedSeconds)
                try await Self.validateRemuxedVideo(destination, sourceURL: sourceURL, expectedSeconds: expectedSeconds)
                return destination
            }

            status = "检测到时间线断点，正在分段转封装…"
            let temporaryDirectory = FileManager.default.temporaryDirectory
                .appendingPathComponent("HLSRemux-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: temporaryDirectory) }

            let chunks = try Self.splitTransportStream(sourceURL, boundaries: boundaries, into: temporaryDirectory)
            var chunkMP4s: [URL] = []
            for (index, chunk) in chunks.enumerated() {
                try Task.checkCancellation()
                status = "分段转封装：\(index + 1)/\(chunks.count)"
                let partMP4 = temporaryDirectory.appendingPathComponent("part-\(index + 1).mp4")
                let asset = AVURLAsset(url: chunk)
                try await exportAssetToMP4(asset, destination: partMP4, expectedSeconds: nil)
                try await Self.validateRemuxedVideo(partMP4, sourceURL: chunk, expectedSeconds: nil)
                chunkMP4s.append(partMP4)
            }

            status = "正在合并 MP4 时间线…"
            try await Self.mergeMP4Segments(chunkMP4s, destination: destination)
            try await Self.validateRemuxedVideo(destination, sourceURL: sourceURL, expectedSeconds: expectedSeconds)
            return destination
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            let remuxError = error
            try? FileManager.default.removeItem(at: destination)
            status = "AVFoundation 无损封装失败，正在尝试 H.264/AAC MP4 转码…"
            do {
                let transcoded = try await transcodeTransportStream(sourceURL, destination: destination)
                try await Self.validateRemuxedVideo(transcoded, sourceURL: sourceURL, expectedSeconds: expectedSeconds)
                return transcoded
            } catch {
                let transcodeError = error
                try? FileManager.default.removeItem(at: destination)
                let summary = await Self.describeSource(sourceURL)
                let audit = Self.auditTransportStream(sourceURL)
                throw NSError(domain: "HLSRemuxFallback", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "AVFoundation 无损 MP4 封装失败：\(Self.detail(of: remuxError))；AVFoundation 转码也失败：\(Self.detail(of: transcodeError))。源流：\(summary)。文件：\(audit)。原始 TS 已保留。"
                ])
            }
        }
    }

    private func exportAssetToMP4(_ asset: AVAsset, destination: URL, expectedSeconds: Double? = nil) async throws {
        var errors: [String] = []
        // 先试 AVAssetReader + AVAssetWriter 直通：不经过导出会话，
        // 能绕开导出会话对该 TS 的拒绝（-11800，连 Passthrough 预设都不可用）。
        if let urlAsset = asset as? AVURLAsset, urlAsset.url.isFileURL {
            do {
                try await Self.passthroughRemux(sourceURL: urlAsset.url, destination: destination)
                return
            } catch {
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                errors.append("reader/writer 直通: \(Self.detail(of: error))")
                try? FileManager.default.removeItem(at: destination)
            }

            // AVFoundation 连轨道都读不出来时（loadTracks 抛 Cannot Open），
            // 换成 VLC 自己的 demuxer/muxer 封装——同一个文件 VLC 能播就能封。
            let staged = FileManager.default.temporaryDirectory
                .appendingPathComponent("VLCRemux-\(UUID().uuidString).mp4")
            let vlcRemuxer = VLCTSRemuxer()
            do {
                _ = try await vlcRemuxer.remux(source: urlAsset.url, destination: staged, timeout: 1800)
                // 大文件收尾慢：解析失败先别判死，多给几轮时间。
                var validationError: Error?
                for attempt in 0..<8 {
                    do {
                        try await Self.validateRemuxedVideo(staged, expectedSeconds: expectedSeconds)
                        validationError = nil
                        break
                    } catch {
                        if error is CancellationError || Task.isCancelled { throw CancellationError() }
                        validationError = error
                        if attempt < 7 { try? await Task.sleep(nanoseconds: 1_000_000_000) }
                    }
                }
                if let validationError { throw validationError }
                try? FileManager.default.removeItem(at: destination)
                try FileManager.default.moveItem(at: staged, to: destination)
                return
            } catch {
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                errors.append("VLC 直封: \(Self.detail(of: error))")
                errors.append("VLC 产物: \(Self.auditMP4(staged))")
                try? FileManager.default.removeItem(at: staged)
            }
        }

        let compatible = AVAssetExportSession.exportPresets(compatibleWith: asset)
        let presets = [AVAssetExportPresetPassthrough, AVAssetExportPresetHighestQuality, AVAssetExportPresetMediumQuality]
            .filter { compatible.contains($0) }
        guard !presets.isEmpty else {
            let detail = errors.isEmpty ? "" : errors.joined(separator: " | ") + "；"
            throw NSError(domain: "HLSRemuxExporter", code: 4, userInfo: [
                NSLocalizedDescriptionKey: detail + "AVFoundation 未提供任何可用的 MP4 导出预设"
            ])
        }
        for preset in presets {
            try Task.checkCancellation()
            try? FileManager.default.removeItem(at: destination)
            guard let exporter = AVAssetExportSession(asset: asset, presetName: preset),
                  exporter.supportedFileTypes.contains(.mp4) else {
                errors.append("\(preset): MP4 export unsupported")
                continue
            }
            exporter.outputURL = destination
            exporter.outputFileType = .mp4
            exporter.shouldOptimizeForNetworkUse = true
            do {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    exporter.exportAsynchronously {
                        switch exporter.status {
                        case .completed: continuation.resume(returning: ())
                        case .failed, .cancelled:
                            let e = exporter.error as NSError?
                            let detail = e.map { "\($0.domain) code=\($0.code): \($0.localizedDescription)" } ?? "no underlying error"
                            continuation.resume(throwing: NSError(domain: "HLSRemuxExporter", code: e?.code ?? 1,
                                userInfo: [NSLocalizedDescriptionKey: "\(preset) failed status=\(exporter.status.rawValue): \(detail)"]))
                        default:
                            continuation.resume(throwing: NSError(domain: "HLSRemuxExporter", code: 2,
                                userInfo: [NSLocalizedDescriptionKey: "Unexpected export status \(exporter.status.rawValue)"]))
                        }
                    }
                }
                let size = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?.int64Value ?? 0
                guard size > 0 else { throw HLSDownloadError.emptyDownload }
                return
            } catch {
                errors.append("\(preset): \(error.localizedDescription)")
                try? FileManager.default.removeItem(at: destination)
            }
        }
        throw NSError(domain: "HLSRemuxExporter", code: 3,
            userInfo: [NSLocalizedDescriptionKey: "AVFoundation MP4 export failed: " + errors.joined(separator: " | ")])
    }

    /// 直接把压缩样本从 TS 搬到 MP4，不重编码，也不经过 AVAssetExportSession。
    nonisolated private static func passthroughRemux(sourceURL: URL, destination: URL) async throws {
        let asset = AVURLAsset(url: sourceURL)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard let videoTrack = videoTracks.first else {
            throw remuxError("源文件没有视频轨道")
        }
        let videoFormats = try await videoTrack.load(.formatDescriptions)
        let videoRange = try await videoTrack.load(.timeRange)
        var startTime = videoRange.start
        let audioTrack = (try await asset.loadTracks(withMediaType: .audio)).first
        var audioFormats: [CMFormatDescription] = []
        if let audioTrack {
            audioFormats = try await audioTrack.load(.formatDescriptions)
            // 两条轨起点可能差几十毫秒，取更早的那个，避免剪掉开头。
            let audioStart = try await audioTrack.load(.timeRange).start
            if CMTimeCompare(audioStart, startTime) < 0 { startTime = audioStart }
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try pumpRemux(
                        asset: asset,
                        videoTrack: videoTrack,
                        videoHint: videoFormats.first,
                        audioTrack: audioTrack,
                        audioHint: audioFormats.first,
                        startTime: startTime,
                        destination: destination
                    )
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }

        let size = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 0 else { throw remuxError("直通写出的 MP4 为空") }
    }

    nonisolated private static func pumpRemux(
        asset: AVAsset,
        videoTrack: AVAssetTrack,
        videoHint: CMFormatDescription?,
        audioTrack: AVAssetTrack?,
        audioHint: CMFormatDescription?,
        startTime: CMTime,
        destination: URL
    ) throws {
        try? FileManager.default.removeItem(at: destination)
        let reader = try AVAssetReader(asset: asset)
        let writer = try AVAssetWriter(outputURL: destination, fileType: .mp4)

        let videoOutput = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: nil)
        videoOutput.alwaysCopiesSampleData = false
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: videoHint)
        videoInput.expectsMediaDataInRealTime = false
        guard reader.canAdd(videoOutput) else { throw remuxError("读取器不接受该视频轨") }
        reader.add(videoOutput)
        guard writer.canAdd(videoInput) else {
            throw remuxError("写入器不接受该视频编码（\(describe(videoHint))），MP4 容器无法承载")
        }
        writer.add(videoInput)

        var audioOutput: AVAssetReaderTrackOutput?
        var audioInput: AVAssetWriterInput?
        if let audioTrack {
            let output = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: nil)
            output.alwaysCopiesSampleData = false
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: audioHint)
            input.expectsMediaDataInRealTime = false
            // 音频装不进 MP4 就只搬视频，至少不整体失败。
            if reader.canAdd(output), writer.canAdd(input) {
                reader.add(output)
                writer.add(input)
                audioOutput = output
                audioInput = input
            }
        }

        guard writer.startWriting() else {
            throw remuxError("无法开始写 MP4：\(writer.error?.localizedDescription ?? "未知原因")")
        }
        writer.startSession(atSourceTime: startTime)
        guard reader.startReading() else {
            writer.cancelWriting()
            throw remuxError("无法读取源文件：\(reader.error?.localizedDescription ?? "未知原因")")
        }

        let queue = DispatchQueue(label: "app.hls.remux.pump")
        let group = DispatchGroup()
        var failure: Error?
        let lock = NSLock()

        func startPump(_ output: AVAssetReaderTrackOutput, _ input: AVAssetWriterInput) {
            group.enter()
            input.requestMediaDataWhenReady(on: queue) {
                while input.isReadyForMoreMediaData {
                    lock.lock()
                    let stopped = failure != nil
                    lock.unlock()
                    if stopped {
                        input.markAsFinished()
                        group.leave()
                        return
                    }

                    guard let sample = output.copyNextSampleBuffer() else {
                        input.markAsFinished()
                        group.leave()
                        return
                    }
                    if !input.append(sample) {
                        lock.lock()
                        failure = remuxError("写入样本失败：\(writer.error?.localizedDescription ?? "未知原因")")
                        lock.unlock()
                        reader.cancelReading()
                        input.markAsFinished()
                        group.leave()
                        return
                    }
                }
            }
        }

        startPump(videoOutput, videoInput)
        if let audioOutput, let audioInput { startPump(audioOutput, audioInput) }

        // 兜底：写入器卡死时不能无限等，直接放弃这条路径交给后面的预设。
        if group.wait(timeout: .now() + 900) == .timedOut {
            reader.cancelReading()
            writer.cancelWriting()
            throw remuxError("直通超时（900 秒），写入器未完成")
        }

        lock.lock()
        let pending = failure
        lock.unlock()
        if let pending {
            reader.cancelReading()
            writer.cancelWriting()
            throw pending
        }
        if reader.status == .failed {
            writer.cancelWriting()
            throw remuxError("读取中途失败：\(reader.error?.localizedDescription ?? "未知原因")")
        }

        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        guard writer.status == .completed else {
            throw remuxError("MP4 写盘未完成（status=\(writer.status.rawValue)）：\(writer.error?.localizedDescription ?? "未知原因")")
        }
    }

    nonisolated private static func remuxError(_ message: String) -> NSError {
        NSError(domain: "HLSRemuxReaderWriter", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    /// 失败信息里只写 localizedDescription 没法定位，把 domain/code 和底层错误一起带上。
    nonisolated private static func detail(of error: Error) -> String {
        let ns = error as NSError
        var text = "\(ns.domain) code=\(ns.code): \(ns.localizedDescription)"
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError {
            text += "；底层 \(underlying.domain) code=\(underlying.code): \(underlying.localizedDescription)"
        }
        return text
    }

    /// 逐片自检：空内容、或被拦截后回 200 的网页，都在这里当场报出来。
    /// 这种片子拼进 TS 之后只会让 AVFoundation 报 Cannot Open，问题被拖到很远的地方。
    nonisolated private static func checkSegmentPayload(_ data: Data, sequence: Int, expectsTransportStream: Bool) throws {
        guard !data.isEmpty else {
            throw NSError(domain: "HLSSegmentCheck", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "第 \(sequence) 片解密后是空内容（服务器回 0 字节或签名已过期）"
            ])
        }
        guard expectsTransportStream, let first = data.first, first == 0x3C else { return }
        let preview = (String(data: data.prefix(160), encoding: .utf8) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\n", with: " ")
        throw NSError(domain: "HLSSegmentCheck", code: 2, userInfo: [
            NSLocalizedDescriptionKey: "第 \(sequence) 片是网页不是视频（被拦截或要求登录）：\(preview)"
        ])
    }

    /// VLC 产物自检：有 ftyp 但没有 moov，就是索引没写完。
    nonisolated private static func auditMP4(_ url: URL) -> String {
        let size = ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value ?? 0
        guard size > 0, let handle = try? FileHandle(forReadingFrom: url) else {
            return size == 0 ? "没有产物（0 B）" : "\(size) B，打不开"
        }
        defer { try? handle.close() }
        var headText = ""
        do {
            if let head = try handle.read(upToCount: 24) {
                headText = String(data: head, encoding: .ascii)?
                    .replacingOccurrences(of: "\0", with: ".") ?? ""
            }
        } catch {}
        var tags: [String] = []
        let window: Int64 = 8 * 1024 * 1024
        let start = size > window ? size - window : 0
        do {
            try handle.seek(toOffset: UInt64(start))
            if let tail = try handle.readToEnd() {
                for tag in ["ftyp", "moov", "mdat", "mvhd", "free"] where tail.range(of: Data(tag.utf8)) != nil {
                    tags.append(tag)
                }
            }
        } catch {}
        return "\(size) B，头部「\(headText)」，尾部 8 MB 含 [\(tags.joined(separator: ","))]"
    }

    /// 只读文件头和长度，用来判断写出来的 TS 本身是不是对齐的。
    nonisolated private static func auditTransportStream(_ url: URL) -> String {
        let size = ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value ?? 0
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return "\(size) B，打不开"
        }
        defer { try? handle.close() }
        let head: Data
        do {
            head = try handle.read(upToCount: 188 * 4) ?? Data()
        } catch {
            head = Data()
        }
        let firstByte = head.first.map { String(format: "0x%02X", $0) } ?? "空"
        var pids: [String] = []
        var index = 0
        while index < 3, (index + 1) * 188 <= head.count {
            let base = index * 188
            let pid = (UInt16(head[base + 1] & 0x1f) << 8) | UInt16(head[base + 2])
            pids.append(String(format: "0x%04X", pid))
            index += 1
        }
        return "\(size) B，188 整除余 \(size % 188)，首字节 \(firstByte)，前三个 PID \(pids.joined(separator: ","))，节目流 \(Self.describeProgramStreams(url))"
    }

    /// 自己解 PAT/PMT 拿到 stream_type：AVFoundation 读不了 TS，
    /// 这里就不能靠它判断编码，否则换成 HEVC 片源都看不出来。
    nonisolated private static func describeProgramStreams(_ url: URL) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "未知" }
        defer { try? handle.close() }
        var buffer = Data()
        do {
            if let head = try handle.read(upToCount: 2 * 1024 * 1024) { buffer = head }
        } catch {
            return "未知"
        }
        var pmtPID: Int?
        var streams: [String] = []
        var offset = 0
        while offset + 188 <= buffer.count {
            let packet = buffer.subdata(in: offset..<(offset + 188))
            offset += 188
            guard packet[0] == 0x47 else { continue }
            let payloadStart = packet[1] & 0x40 != 0
            let pid = (Int(packet[1] & 0x1f) << 8) | Int(packet[2])
            let adaptation = (packet[3] >> 4) & 0x03
            guard adaptation == 1 || adaptation == 3, payloadStart else { continue }
            var start = 4
            if adaptation == 3 {
                start += 1 + Int(packet[4])
            }
            guard start + 4 < 188 else { continue }
            let payload = packet.subdata(in: start..<188)
            let pointer = Int(payload[0])
            let base = 1 + pointer
            guard base + 12 < payload.count else { continue }
            let tableID = payload[base]
            if pid == 0, tableID == 0x00, pmtPID == nil {
                pmtPID = (Int(payload[base + 10] & 0x1f) << 8) | Int(payload[base + 11])
            } else if let target = pmtPID, pid == target, tableID == 0x02 {
                let programInfoLength = (Int(payload[base + 10] & 0x0f) << 8) | Int(payload[base + 11])
                let sectionLength = (Int(payload[base + 1] & 0x0f) << 8) | Int(payload[base + 2])
                let sectionEnd = min(base + 3 + sectionLength - 4, payload.count)
                var cursor = base + 12 + programInfoLength
                while cursor + 5 <= sectionEnd {
                    let streamType = payload[cursor]
                    let esPID = (Int(payload[cursor + 1] & 0x1f) << 8) | Int(payload[cursor + 2])
                    let esInfoLength = (Int(payload[cursor + 3] & 0x0f) << 8) | Int(payload[cursor + 4])
                    streams.append("\(String(format: "0x%04X", esPID))=\(streamTypeName(streamType))")
                    cursor += 5 + esInfoLength
                }
                if !streams.isEmpty { break }
            }
        }
        return streams.isEmpty ? "PMT 未解析" : streams.joined(separator: ",")
    }

    /// mm:ss / h:mm:ss，用在断点位置提示里。
    nonisolated private static func timecode(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }

    nonisolated private static func streamTypeName(_ type: UInt8) -> String {
        switch type {
        case 0x1B: return "H.264"
        case 0x24: return "HEVC"
        case 0x02: return "MPEG-2"
        case 0x0F: return "AAC(ADTS)"
        case 0x11: return "AAC(LATM)"
        case 0x03, 0x04: return "MP3/MPEG-Audio"
        case 0x81: return "AC-3"
        case 0x87: return "E-AC-3"
        default: return String(format: "0x%02X", type)
        }
    }

    /// 供失败信息使用：把 codec/profile/分辨率/像素格式、采样率/声道压成一行。
    nonisolated private static func describeSource(_ url: URL) async -> String {
        let asset = AVURLAsset(url: url)
        var parts: [String] = []
        if let video = (try? await asset.loadTracks(withMediaType: .video))?.first,
           let format = try? await video.load(.formatDescriptions).first {
            parts.append(describe(format))
        }
        if let audio = (try? await asset.loadTracks(withMediaType: .audio))?.first,
           let format = try? await audio.load(.formatDescriptions).first {
            parts.append(describe(format))
        }
        return parts.isEmpty ? "无法读取轨道信息" : parts.joined(separator: " + ")
    }

    nonisolated private static func describe(_ format: CMFormatDescription?) -> String {
        guard let format else { return "未知格式" }
        let code = fourCC(CMFormatDescriptionGetMediaSubType(format))
        switch CMFormatDescriptionGetMediaType(format) {
        case kCMMediaType_Video:
            let size = CMVideoFormatDescriptionGetDimensions(format)
            let profile = describeVideoProfile(format)
            return "\(code) \(size.width)x\(size.height)\(profile.isEmpty ? "" : " " + profile)"
        case kCMMediaType_Audio:
            if let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee {
                let rate = Int(asbd.mSampleRate.rounded())
                return "\(code) \(rate)Hz \(Int(asbd.mChannelsPerFrame))ch"
            }
            return code
        default:
            return code
        }
    }

    nonisolated private static func describeVideoProfile(_ format: CMFormatDescription) -> String {
        // iOS 26 SDK 没暴露 ProfileLevel 的 Swift 常量，按后缀从扩展字典里取；
        // 取不到就只报 codec，不影响转封装主流程。
        guard let extensions = CMFormatDescriptionGetExtensions(format) as? [String: Any],
              let level = extensions.first(where: { $0.key.hasSuffix("ProfileLevel") })?.value as? Int
        else { return "" }
        let profile = (level >> 16) & 0xff
        var parts: [String] = []
        switch profile {
        case 66: parts.append("Baseline")
        case 77: parts.append("Main")
        case 88: parts.append("Extended")
        case 100: parts.append("High")
        case 110: parts.append("High10")
        case 122: parts.append("High422")
        case 244: parts.append("High444")
        default: parts.append("profile=\(profile)")
        }
        let levelIDC = level & 0xff
        if levelIDC > 0 { parts.append("L\(Double(levelIDC) / 10.0)") }
        return parts.joined(separator: " ")
    }

    nonisolated private static func fourCC(_ value: FourCharCode) -> String {
        let scalars = [24, 16, 8, 0].map { shift -> Character in
            let byte = UInt8((value >> UInt32(shift)) & 0xff)
            return (32...126).contains(byte) ? Character(UnicodeScalar(byte)) : "?"
        }
        return String(scalars)
    }

    private func transcodeTransportStream(_ sourceURL: URL, destination: URL) async throws -> URL {
        let asset = AVURLAsset(url: sourceURL)
        guard let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHighestQuality) else {
            throw HLSDownloadError.invalidResponse
        }
        try? FileManager.default.removeItem(at: destination)
        exporter.outputURL = destination
        exporter.outputFileType = .mp4
        exporter.shouldOptimizeForNetworkUse = true
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            exporter.exportAsynchronously {
                switch exporter.status {
                case .completed:
                    continuation.resume(returning: ())
                case .failed, .cancelled:
                    continuation.resume(throwing: exporter.error ?? NSError(
                        domain: "HLSRemuxTranscode", code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "MP4 转码失败"]
                    ))
                default:
                    continuation.resume(throwing: NSError(
                        domain: "HLSRemuxTranscode", code: 2,
                        userInfo: [NSLocalizedDescriptionKey: "MP4 转码未正常完成"]
                    ))
                }
            }
        }
        return destination
    }

    private static func splitTransportStream(_ sourceURL: URL, boundaries: [UInt64], into directory: URL) throws -> [URL] {
        let size = (try FileManager.default.attributesOfItem(atPath: sourceURL.path)[.size] as? NSNumber)?.uint64Value ?? 0
        let validBoundaries = boundaries.filter { $0 > 0 && $0 < size }
        let offsets = [UInt64(0)] + validBoundaries + [size]
        let input = try FileHandle(forReadingFrom: sourceURL)
        defer { try? input.close() }
        var chunks: [URL] = []

        for index in 0..<(offsets.count - 1) {
            let start = offsets[index]
            var remaining = offsets[index + 1] - start
            guard remaining > 0 else { continue }
            let destination = directory.appendingPathComponent("part-\(index + 1).ts")
            guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
                throw HLSDownloadError.invalidResponse
            }
            let output = try FileHandle(forWritingTo: destination)
            defer { try? output.close() }
            try input.seek(toOffset: start)
            while remaining > 0 {
                let amount = Int(min(UInt64(1024 * 1024), remaining))
                let data = try input.read(upToCount: amount) ?? Data()
                guard !data.isEmpty else { throw HLSDownloadError.invalidRange }
                try output.write(contentsOf: data)
                remaining -= UInt64(data.count)
            }
            try output.synchronize()
            chunks.append(destination)
        }
        guard chunks.count > 1 else { throw HLSDownloadError.invalidRange }
        return chunks
    }

    private static func mergeMP4Segments(_ segments: [URL], destination: URL) async throws {
        guard !segments.isEmpty else { throw HLSDownloadError.emptyDownload }
        let composition = AVMutableComposition()
        guard let videoCompositionTrack = composition.addMutableTrack(
            withMediaType: .video,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else { throw HLSDownloadError.invalidResponse }
        let audioCompositionTrack = composition.addMutableTrack(
            withMediaType: .audio,
            preferredTrackID: kCMPersistentTrackID_Invalid
        )
        var cursor = CMTime.zero

        for segmentURL in segments {
            let asset = AVURLAsset(url: segmentURL)
            let sourceVideoTracks = try await asset.loadTracks(withMediaType: .video)
            guard let sourceVideoTrack = sourceVideoTracks.first else {
                throw NSError(domain: "HLSRemux", code: 10, userInfo: [NSLocalizedDescriptionKey: "分段 MP4 缺少视频轨道"])
            }
            let videoRange = try await sourceVideoTrack.load(.timeRange)
            try videoCompositionTrack.insertTimeRange(videoRange, of: sourceVideoTrack, at: cursor)

            if let audioCompositionTrack {
                let sourceAudioTracks = try await asset.loadTracks(withMediaType: .audio)
                if let sourceAudioTrack = sourceAudioTracks.first {
                    let audioRange = try await sourceAudioTrack.load(.timeRange)
                    try audioCompositionTrack.insertTimeRange(audioRange, of: sourceAudioTrack, at: cursor)
                }
            }
            cursor = CMTimeAdd(cursor, videoRange.duration)
        }

        try? FileManager.default.removeItem(at: destination)
        guard let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
            throw HLSDownloadError.invalidResponse
        }
        exporter.outputURL = destination
        exporter.outputFileType = .mp4
        exporter.shouldOptimizeForNetworkUse = true
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            exporter.exportAsynchronously {
                switch exporter.status {
                case .completed:
                    continuation.resume(returning: ())
                case .failed, .cancelled:
                    continuation.resume(throwing: exporter.error ?? NSError(
                        domain: "HLSRemux",
                        code: 11,
                        userInfo: [NSLocalizedDescriptionKey: "分段 MP4 合并失败"]
                    ))
                default:
                    continuation.resume(throwing: NSError(
                        domain: "HLSRemux",
                        code: 12,
                        userInfo: [NSLocalizedDescriptionKey: "MP4 合并未正常完成"]
                    ))
                }
            }
        }
    }

    private static func validateRemuxedVideo(_ url: URL, sourceURL: URL? = nil, expectedSeconds: Double? = nil) async throws {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.load(.tracks)
        guard let videoTrack = tracks.first(where: { $0.mediaType == .video }) else {
            throw NSError(domain: "HLSRemuxValidation", code: 1, userInfo: [NSLocalizedDescriptionKey: "转换结果没有视频轨道"])
        }
        let assetDuration = CMTimeGetSeconds(try await asset.load(.duration))
        let videoRange = try await videoTrack.load(.timeRange)
        let videoDuration = CMTimeGetSeconds(videoRange.duration)
        // 广告分片被摘掉以后，正文的 PTS 会在中间空出一大段，MP4 容器时长按时间轴算
        // 就会虚长（例如视频 82 秒 / 文件 189 秒），这并不是索引损坏。
        // 下载时我们知道保留分片的时长总和，用它对得上就算封装完整。
        let matchesContainer = assetDuration.isFinite && videoDuration >= assetDuration * 0.90
        var matchesContent = false
        if let expectedSeconds, expectedSeconds > 1 {
            let tolerance = max(5, expectedSeconds * 0.15)
            matchesContent = abs(videoDuration - expectedSeconds) <= tolerance
        }
        guard assetDuration.isFinite, videoDuration.isFinite, videoDuration > 0,
              matchesContainer || matchesContent else {
            let expectedText = expectedSeconds.map { "，分片总时长 \(Int($0)) 秒" } ?? ""
            throw NSError(domain: "HLSRemuxValidation", code: 2, userInfo: [NSLocalizedDescriptionKey: "视频轨道时长明显短于文件总时长（视频 \(Int(max(0, videoDuration))) 秒 / 文件 \(Int(max(0, assetDuration))) 秒\(expectedText)）"])
        }
        if !matchesContainer, matchesContent {
            await AppDiagnostics.shared.log("HLSRemux", "容器时长含广告缺口：视频 \(Int(videoDuration)) 秒 / 文件 \(Int(assetDuration)) 秒，按分片总时长 \(Int(expectedSeconds ?? 0)) 秒判定通过")
        }
        if let sourceURL {
            // 源 TS 打不开是另一件事，不能让它把「输出 MP4 是否合格」的结论带偏：
            // 读不到源音频轨就跳过音频比对，而不是直接判失败。
            let source = AVURLAsset(url: sourceURL)
            if let sourceAudioTracks = try? await source.loadTracks(withMediaType: .audio),
               !sourceAudioTracks.isEmpty {
                let outputAudioTracks = try await asset.loadTracks(withMediaType: .audio)
                guard let audioTrack = outputAudioTracks.first else {
                    throw NSError(domain: "HLSRemuxValidation", code: 7, userInfo: [NSLocalizedDescriptionKey: "原始 TS 含音频，但 MP4 输出缺少音频轨道"])
                }
                let audioRange = try await audioTrack.load(.timeRange)
                let audioDuration = CMTimeGetSeconds(audioRange.duration)
                guard audioDuration.isFinite, audioDuration > 0,
                      audioDuration >= assetDuration * 0.80 else {
                    throw NSError(domain: "HLSRemuxValidation", code: 8, userInfo: [NSLocalizedDescriptionKey: "MP4 音频轨道时长异常或明显不完整"])
                }
            }
        }
        // 抽样解码头尾两段：以前是整片 32BGRA 全解，500 MB 的片子会把主线程
        // 焊死几分钟，系统看门狗直接杀进程（表现为“卡死→闪退”）。
        _ = try await Self.decodeWindows(url)
    }

    /// 头 3 秒 + 尾 3 秒各解若干帧，跑在后台线程，代价和片长无关。
    nonisolated private static func decodeWindows(_ url: URL) async throws -> Int {
        try await Task.detached(priority: .utility) { () -> Int in
            let asset = AVURLAsset(url: url)
            guard let track = asset.tracks(withMediaType: .video).first else {
                throw NSError(domain: "HLSRemuxValidation", code: 1, userInfo: [NSLocalizedDescriptionKey: "转换结果没有视频轨道"])
            }
            let duration = CMTimeGetSeconds(asset.duration)
            guard duration.isFinite, duration > 0 else {
                throw NSError(domain: "HLSRemuxValidation", code: 2, userInfo: [NSLocalizedDescriptionKey: "转换结果没有有效时长"])
            }
            let span = CMTime(seconds: 3, preferredTimescale: 600)
            let windows: [CMTimeRange] = [
                CMTimeRange(start: .zero, duration: span),
                CMTimeRange(start: CMTime(seconds: max(0, duration - 3), preferredTimescale: 600), duration: span)
            ]
            var decoded = 0
            for window in windows {
                let reader = try AVAssetReader(asset: asset)
                reader.timeRange = window
                let output = AVAssetReaderTrackOutput(
                    track: track,
                    outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
                )
                output.alwaysCopiesSampleData = false
                guard reader.canAdd(output) else {
                    throw NSError(domain: "HLSRemuxValidation", code: 3, userInfo: [NSLocalizedDescriptionKey: "无法建立视频解码读取器"])
                }
                reader.add(output)
                guard reader.startReading() else {
                    throw reader.error ?? NSError(domain: "HLSRemuxValidation", code: 4, userInfo: [NSLocalizedDescriptionKey: "视频解码器无法启动"])
                }
                var windowFrames = 0
                while let sample = output.copyNextSampleBuffer() {
                    if let pixelBuffer = CMSampleBufferGetImageBuffer(sample),
                       CVPixelBufferGetWidth(pixelBuffer) > 0,
                       CVPixelBufferGetHeight(pixelBuffer) > 0 {
                        decoded += 1
                        windowFrames += 1
                    }
                    if windowFrames >= 90 {
                        reader.cancelReading()
                        break
                    }
                }
                if reader.status == .failed {
                    throw reader.error ?? NSError(domain: "HLSRemuxValidation", code: 6, userInfo: [NSLocalizedDescriptionKey: "MP4 解码校验失败"])
                }
            }
            guard decoded > 0 else {
                throw NSError(domain: "HLSRemuxValidation", code: 5, userInfo: [NSLocalizedDescriptionKey: "MP4 视频轨道存在但画面解码失败"])
            }
            return decoded
        }.value
    }

    private func fetchText(_ url: URL, cookies: [HTTPCookie]) async throws -> (text: String, finalURL: URL) {
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        applyCookies(cookies, for: url, to: &request)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw HLSDownloadError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else { throw HLSDownloadError.httpStatus(http.statusCode) }
        guard let text = String(data: data, encoding: .utf8) else { throw HLSDownloadError.invalidResponse }
        return (text, http.url ?? url)
    }

    private func fetchKey(_ key: HLSKey, cookies: [HTTPCookie]) async throws -> Data {
        guard let url = key.url else { throw HLSDownloadError.unsupportedEncryption }
        if let cached = keyCache[url] { return cached }
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        applyCookies(cookies, for: url, to: &request)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw HLSDownloadError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else { throw HLSDownloadError.httpStatus(http.statusCode) }
        guard data.count == kCCKeySizeAES128 else { throw HLSDownloadError.invalidKey }
        keyCache[url] = data
        return data
    }

    private func fetchTemporaryFile(_ url: URL, range: HLSByteRange?, cookies: [HTTPCookie]) async throws -> (fileURL: URL, statusCode: Int) {
        var request = URLRequest(url: url)
        request.timeoutInterval = 120
        applyCookies(cookies, for: url, to: &request)
        if let range {
            request.setValue("bytes=\(range.offset)-\(range.offset + range.length - 1)", forHTTPHeaderField: "Range")
        }
        let (fileURL, response) = try await URLSession.shared.download(for: request)
        guard let http = response as? HTTPURLResponse else { throw HLSDownloadError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else { throw HLSDownloadError.httpStatus(http.statusCode) }
        if range != nil && http.statusCode != 200 && http.statusCode != 206 {
            throw HLSDownloadError.invalidRange
        }
        let downloadedSize = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        guard downloadedSize > 0 else {
            try? FileManager.default.removeItem(at: fileURL)
            throw HLSDownloadError.emptyDownload
        }
        if let range, http.statusCode == 206, downloadedSize != range.length {
            try? FileManager.default.removeItem(at: fileURL)
            throw HLSDownloadError.invalidRange
        }
        return (fileURL, http.statusCode)
    }

    nonisolated private static func appendDownloadedFile(_ item: (fileURL: URL, statusCode: Int), range: HLSByteRange?, to output: FileHandle) throws {
        let input = try FileHandle(forReadingFrom: item.fileURL)
        defer { try? input.close() }

        var remaining: Int64?
        if let range {
            if item.statusCode == 200 {
                try input.seek(toOffset: UInt64(range.offset))
            }
            remaining = range.length
        }

        while true {
            let requested = remaining.map { Int(min(Int64(1024 * 1024), $0)) } ?? (1024 * 1024)
            if requested == 0 { break }
            let chunk = try input.read(upToCount: requested) ?? Data()
            if chunk.isEmpty { break }
            try output.write(contentsOf: chunk)
            if let count = remaining {
                remaining = count - Int64(chunk.count)
            }
        }
        if let remaining, remaining != 0 { throw HLSDownloadError.invalidRange }
    }

    nonisolated private static func readDownloadedBytes(_ item: (fileURL: URL, statusCode: Int), range: HLSByteRange?) throws -> Data {
        let input = try FileHandle(forReadingFrom: item.fileURL)
        defer { try? input.close() }
        if let range {
            if item.statusCode == 200 { try input.seek(toOffset: UInt64(range.offset)) }
            guard let data = try input.read(upToCount: Int(range.length)), data.count == Int(range.length) else {
                throw HLSDownloadError.invalidRange
            }
            return data
        }
        return try Data(contentsOf: item.fileURL, options: [.mappedIfSafe])
    }


    private func applyCookies(_ cookies: [HTTPCookie], for url: URL, to request: inout URLRequest) {
        guard let host = url.host?.lowercased() else { return }
        let matching = cookies.filter { cookie in
            let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            let domainMatches = host == domain || host.hasSuffix("." + domain)
            let pathMatches = url.path.hasPrefix(cookie.path)
            let secureMatches = !cookie.isSecure || url.scheme?.lowercased() == "https"
            return domainMatches && pathMatches && secureMatches
        }
        if let cookieHeader = HTTPCookie.requestHeaderFields(with: matching)["Cookie"] {
            request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        }
    }

    nonisolated private static func sequenceIV(_ sequence: Int) -> Data {
        var value = UInt64(max(0, sequence)).bigEndian
        var bytes = [UInt8](repeating: 0, count: 16)
        withUnsafeBytes(of: &value) { raw in
            bytes.replaceSubrange(8..<16, with: raw)
        }
        return Data(bytes)
    }

    nonisolated private static func decryptAES128(_ input: Data, key: Data, iv: Data) throws -> Data {
        guard key.count == kCCKeySizeAES128, iv.count == kCCBlockSizeAES128 else {
            throw HLSDownloadError.invalidKey
        }
        var output = [UInt8](repeating: 0, count: input.count + kCCBlockSizeAES128)
        var moved: size_t = 0
        let outputCapacity = output.count
        let status = key.withUnsafeBytes { keyBytes in
            iv.withUnsafeBytes { ivBytes in
                input.withUnsafeBytes { inputBytes in
                    output.withUnsafeMutableBytes { outputBytes in
                        CCCrypt(
                            CCOperation(kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyBytes.baseAddress,
                            key.count,
                            ivBytes.baseAddress,
                            inputBytes.baseAddress,
                            input.count,
                            outputBytes.baseAddress,
                            outputCapacity,
                            &moved
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess else { throw HLSDownloadError.invalidResponse }
        return Data(output.prefix(Int(moved)))
    }
}
