import Foundation
import CryptoKit

enum HLSPlaybackAdFilter {
    struct Result {
        let playlistURL: URL
        let removedSegmentCount: Int
    }

    /// 判断这个地址是不是 HLS 播放列表。
    /// 不能只看扩展名：有些站的播放地址没有 .m3u8（甚至带查询串），内容却是 HLS。
    static func looksLikeHLS(url: URL, headers: [String: String] = [:]) async -> Bool {
        let ext = url.pathExtension.lowercased()
        if ext == "m3u8" || ext == "m3u" { return true }
        if ["mp4", "mov", "m4v", "ts", "mkv", "avi", "webm", "flv", "mpd",
            "mp3", "m4a", "aac", "wav"].contains(ext) {
            return false
        }
        var head = URLRequest(url: url)
        head.httpMethod = "HEAD"
        head.timeoutInterval = 8
        head.setValue("application/vnd.apple.mpegurl, application/x-mpegURL, */*", forHTTPHeaderField: "Accept")
        for (name, value) in headers { head.setValue(value, forHTTPHeaderField: name) }
        if let (_, response) = try? await URLSession.shared.data(for: head),
           let http = response as? HTTPURLResponse {
            let mime = (http.mimeType ?? "").lowercased()
            if mime.contains("mpegurl") { return true }
            if mime.hasPrefix("video/") || mime.hasPrefix("audio/") { return false }
        }
        // Content-Type 不可靠时拉前 4KB 看魔数。用字节流读够就停，避免有的源无视 Range 直接吐整段。
        var probe = URLRequest(url: url)
        probe.timeoutInterval = 8
        probe.setValue("bytes=0-4095", forHTTPHeaderField: "Range")
        for (name, value) in headers { probe.setValue(value, forHTTPHeaderField: name) }
        guard let (bytes, _) = try? await URLSession.shared.bytes(for: probe) else { return false }
        var buffer = Data()
        do {
            for try await byte in bytes {
                buffer.append(byte)
                if buffer.count >= 4096 { break }
            }
        } catch {
            // 读到一半断开也拿前缀判断
        }
        let prefix = String(decoding: buffer, as: UTF8.self)
        return prefix.contains("#EXTM3U") || prefix.contains("#EXT-X-")
    }

    static func prepare(url: URL, headers: [String: String] = [:]) async throws -> Result? {
        var playlistURL = url
        var playlistText = ""
        var parsed: HLSPlaylist?

        for _ in 0..<3 {
            var request = URLRequest(url: playlistURL)
            request.timeoutInterval = 25
            request.setValue("application/vnd.apple.mpegurl, application/x-mpegURL, */*", forHTTPHeaderField: "Accept")
            for (name, value) in headers {
                request.setValue(value, forHTTPHeaderField: name)
            }
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode),
                  let text = String(data: data, encoding: .utf8) else {
                throw HLSParserError.invalidURL
            }
            playlistText = text
            let finalURL = http.url ?? playlistURL
            let current = try HLSParser.parse(text, baseURL: finalURL)
            if let variant = current.variants.first {
                playlistURL = variant.url
                continue
            }
            playlistURL = finalURL
            parsed = current
            break
        }

        guard let parsed, parsed.isEndList else { return nil }
        guard let filtered = filtered(text: playlistText, baseURL: playlistURL, parsed: parsed) else { return nil }
        let removedCount = filtered.removedSegmentCount
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("HLSFilteredPlaylists", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let digest = SHA256.hash(data: Data((url.absoluteString + filtered.body).utf8))
            .map { String(format: "%02x", $0) }.joined()
        let destination = directory.appendingPathComponent(digest + ".m3u8")
        let body = filtered.body
        try body.write(to: destination, atomically: true, encoding: .utf8)
        // 优先用本地 HTTP 提供：AVPlayer 读 file:// 的列表时，远端 AES key 常常拉不动，
        // 表现是一直转圈然后判超时回退。走 127.0.0.1 就和在线播放完全一致了。
        if let served = LocalPlaylistServer.shared.url(forPlaylist: body, id: String(digest.prefix(16))) {
            await AppDiagnostics.shared.log("ADFILTER", "过滤列表改由本地 http 提供：\(served.absoluteString)")
            return Result(playlistURL: served, removedSegmentCount: removedCount)
        }
        await AppDiagnostics.shared.log("ADFILTER", "本地 http 未就绪，过滤列表仍用文件地址")
        return Result(playlistURL: destination, removedSegmentCount: removedCount)
    }

    struct FilteredText {
        let body: String
        let removedSegmentCount: Int
    }

    /// 纯文本级过滤：把标记为广告的分片和它专属的标签从列表里摘掉。
    /// 缓存代理拿到列表后直接调这里复用，不必为了去广告再拉一次 m3u8——
    /// 那条重复请求正是之前「过滤超时 → 回退原始列表 → 广告照播」的来源。
    static func filtered(text: String, baseURL: URL, parsed: HLSPlaylist) -> FilteredText? {
        let adURLs = Set(parsed.segments.filter(\.isAd).map { $0.url.absoluteString })
        guard !adURLs.isEmpty else { return nil }

        let lines = text
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        var output: [String] = []
        let firstRetainedSequence = parsed.segments.first(where: { !$0.isAd })?.sequence ?? parsed.mediaSequence
        var pendingSegmentTags: [String] = []
        var carryDiscontinuity = false
        var hasEmittedSegment = false
        for line in lines {
            if line.hasPrefix("#EXTINF:") {
                pendingSegmentTags.append(line)
            } else if !line.hasPrefix("#") {
                guard let absoluteURL = URL(string: line, relativeTo: baseURL)?.absoluteURL else {
                    return nil
                }
                if !adURLs.contains(absoluteURL.absoluteString) {
                    // 开头那段广告被删掉后，第一个保留分片前面不能挂 EXT-X-DISCONTINUITY：
                    // 播放列表首个分片前带断点属于非法用法，AVPlayer 会直接卡在加载态。
                    if carryDiscontinuity, hasEmittedSegment, !pendingSegmentTags.contains("#EXT-X-DISCONTINUITY") {
                        output.append("#EXT-X-DISCONTINUITY")
                    }
                    // KEY 行里也是相对 URI。过滤后的列表落在沙盒里，原样带过去会被解析成
                    // file:///... 的密钥地址，AVPlayer 拉不到 key 就一直卡在 unknown。
                    let emittedTags = hasEmittedSegment
                        ? pendingSegmentTags
                        : pendingSegmentTags.filter { $0 != "#EXT-X-DISCONTINUITY" }
                    output.append(contentsOf: emittedTags.map { rewriteURIAttributes(in: $0, relativeTo: baseURL) })
                    output.append(absoluteURL.absoluteString)
                    carryDiscontinuity = false
                    hasEmittedSegment = true
                } else if pendingSegmentTags.contains("#EXT-X-DISCONTINUITY") {
                    carryDiscontinuity = true
                }
                pendingSegmentTags.removeAll(keepingCapacity: true)
            } else if isSegmentScopedTag(line) {
                pendingSegmentTags.append(line)
            } else if isAdDateRange(line) {
                continue
            } else if line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                output.append("#EXT-X-MEDIA-SEQUENCE:\(firstRetainedSequence)")
            } else {
                output.append(rewriteURIAttributes(in: line, relativeTo: baseURL))
            }
        }

        guard output.contains(where: { !$0.hasPrefix("#") }) else { return nil }
        let removedCount = parsed.segments.filter(\.isAd).count
        let keptCount = parsed.segments.count - removedCount
        let keyCount = output.filter { $0.hasPrefix("#EXT-X-KEY:") }.count
        Task { await AppDiagnostics.shared.log("ADFILTER", "过滤播放列表 保留 \(keptCount) 片 / 删除 \(removedCount) 片，KEY 行 \(keyCount) 条") }
        return FilteredText(body: output.joined(separator: "\n") + "\n", removedSegmentCount: removedCount)
    }

    private static func isSegmentScopedTag(_ line: String) -> Bool {
        // KEY 也按“下一条保留分片”持有：广告块自带的 METHOD=NONE 不会漏到正文里，
        // 也不会在列表末尾留下一条不作用于任何分片的 KEY。
        line.hasPrefix("#EXT-X-KEY:") ||
        line.hasPrefix("#EXT-X-BYTERANGE:") ||
        line == "#EXT-X-DISCONTINUITY" ||
        line.hasPrefix("#EXT-X-PROGRAM-DATE-TIME:") ||
        line == "#EXT-X-GAP" ||
        line.hasPrefix("#EXT-X-CUE-OUT") ||
        line.hasPrefix("#EXT-X-CUE-IN") ||
        line.hasPrefix("#EXT-X-SCTE35-OUT:") ||
        line.hasPrefix("#EXT-X-SCTE35-IN:")
    }

    private static func isAdDateRange(_ line: String) -> Bool {
        guard line.hasPrefix("#EXT-X-DATERANGE:") else { return false }
        let value = line.lowercased()
        return value.contains("class=\"ad") ||
            value.contains("interstitial") ||
            value.contains("scte35-out") ||
            value.contains("splice")
    }

    private static func rewriteURIAttributes(in line: String, relativeTo baseURL: URL) -> String {
        guard line.contains("URI=\""),
              let regex = try? NSRegularExpression(pattern: #"URI="([^"]+)""#) else { return line }
        var result = line
        let matches = regex.matches(in: line, range: NSRange(line.startIndex..., in: line))
        for match in matches.reversed() {
            guard let range = Range(match.range(at: 1), in: result),
                  let absolute = URL(string: String(result[range]), relativeTo: baseURL)?.absoluteURL else { continue }
            result.replaceSubrange(range, with: absolute.absoluteString)
        }
        return result
    }
}
