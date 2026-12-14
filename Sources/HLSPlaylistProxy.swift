import Foundation

/// 把 m3u8 里的媒体资源换成本地缓存服务地址。
///
/// 处理对象：
/// - 分片行
/// - `#EXT-X-KEY` 的 URI（AES-128 key 也缓存，拖动回看不用再握手）
/// - `#EXT-X-MAP` 的 URI（fMP4 的初始化段）
///
/// 主列表会先下钻到第一个清晰度，和现有广告过滤的判断保持一致。
enum HLSPlaylistProxy {
    struct Result {
        let url: URL
        let segmentCount: Int
    }

    static func proxy(url: URL, headers: [String: String], stripAds: Bool = false) async throws -> Result? {
        var playlistURL = url
        var text = ""

        for _ in 0..<3 {
            // 这个站偶尔直接甩 TLS 错误（A TLS error caused the secure connection to fail），
            // 隔一秒重试一次多半就正常；原来一失败就整条代理链放弃。
            do {
                text = try await fetchText(playlistURL, headers: headers)
            } catch {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                text = try await fetchText(playlistURL, headers: headers)
            }
            let parsed = try HLSParser.parse(text, baseURL: playlistURL)
            if let variant = parsed.variants.first {
                playlistURL = variant.url
                continue
            }
            break
        }

        let parsed = try HLSParser.parse(text, baseURL: playlistURL)
        guard !parsed.segments.isEmpty else {
            await AppDiagnostics.shared.log("CACHE", "跳过代理：播放列表里没有分片")
            return nil
        }
        // FairPlay 的 skd:// 密钥是系统解密流程托管的，改成 http 直接播不了，原样直连。
        guard !text.contains("skd://") else {
            await AppDiagnostics.shared.log("CACHE", "跳过代理：FairPlay skd:// 密钥")
            return nil
        }
        guard let serverBase = LocalPlaylistServer.shared.baseURL else {
            await AppDiagnostics.shared.log("CACHE", "跳过代理：本地播放服务没起来")
            return nil
        }

        // 去广告在这里一起做：列表只拉一次，避免为了过滤再请求一遍（慢站会超时回退成带广告）。
        var lines = text
        var removedAds = 0
        if stripAds, let filtered = HLSPlaybackAdFilter.filtered(text: text, baseURL: playlistURL, parsed: parsed) {
            lines = filtered.body
            removedAds = filtered.removedSegmentCount
        }

        let rewritten = rewrite(text: lines, baseURL: playlistURL, serverBase: serverBase, headers: headers)
        guard rewritten.segmentCount > 0 else { return nil }
        HLSSegmentCache.shared.registerSequence(rewritten.keys, durations: rewritten.durations)
        HLSSegmentCache.shared.fillEpisode(rewritten.keys)
        guard let localURL = LocalPlaylistServer.shared.url(
            forPlaylist: rewritten.body,
            id: "cache-" + String(HLSSegmentCache.key(for: url).prefix(16))
        ) else { return nil }

        if removedAds > 0 {
            await AppDiagnostics.shared.log("CACHE", "代理时跳过广告分片 \(removedAds) 个")
        }
        return Result(url: localURL, segmentCount: rewritten.segmentCount)
    }

    private static func fetchText(_ url: URL, headers: [String: String]) async throws -> String {
        var request = URLRequest(url: url)
        request.timeoutInterval = 12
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
        return text
    }

    private static func rewrite(
        text: String,
        baseURL: URL,
        serverBase: URL,
        headers: [String: String]
    ) -> (body: String, segmentCount: Int, keys: [String], durations: [Double]) {
        let lines = text
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        var output: [String] = []
        var keys: [String] = []
        var durations: [Double] = []
        var pendingDuration: Double = 0

        for line in lines {
            if line.hasPrefix("#") {
                if line.hasPrefix("#EXTINF:") {
                    let value = line.dropFirst("#EXTINF:".count).split(separator: ",").first ?? ""
                    pendingDuration = Double(String(value).trimmingCharacters(in: .whitespaces)) ?? 0
                }
                if line.hasPrefix("#EXT-X-KEY:"), let rewritten = rewriteURI(in: line, baseURL: baseURL, serverBase: serverBase, route: "key", headers: headers) {
                    output.append(rewritten)
                } else if line.hasPrefix("#EXT-X-MAP:"), let rewritten = rewriteURI(in: line, baseURL: baseURL, serverBase: serverBase, route: "seg", headers: headers) {
                    output.append(rewritten)
                } else if line.hasPrefix("#EXT-X-I-FRAME-STREAM-INF:"), let rewritten = rewriteURI(in: line, baseURL: baseURL, serverBase: serverBase, route: "seg", headers: headers) {
                    output.append(rewritten)
                } else {
                    output.append(line)
                }
                continue
            }
            guard let absolute = URL(string: line, relativeTo: baseURL)?.absoluteURL else {
                output.append(line)
                continue
            }
            let key = HLSSegmentCache.shared.register(remote: absolute, headers: headers)
            output.append(serverBase.appendingPathComponent("seg").appendingPathComponent(key).absoluteString)
            keys.append(key)
            durations.append(pendingDuration)
            pendingDuration = 0
        }

        return (output.joined(separator: "\n") + "\n", keys.count, keys, durations)
    }

    /// 只替换标签里的 `URI="..."`，其余属性原样保留。
    private static func rewriteURI(
        in line: String,
        baseURL: URL,
        serverBase: URL,
        route: String,
        headers: [String: String]
    ) -> String? {
        guard let regex = try? NSRegularExpression(pattern: #"URI="([^"]+)""#) else { return nil }
        let matches = regex.matches(in: line, range: NSRange(line.startIndex..., in: line))
        guard let match = matches.first,
              let range = Range(match.range(at: 1), in: line),
              let absolute = URL(string: String(line[range]), relativeTo: baseURL)?.absoluteURL else {
            return line
        }
        let key = HLSSegmentCache.shared.register(remote: absolute, headers: headers)
        var result = line
        result.replaceSubrange(range, with: serverBase.appendingPathComponent(route).appendingPathComponent(key).absoluteString)
        return result
    }
}
