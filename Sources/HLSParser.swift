import Foundation

enum HLSParserError: LocalizedError {
    case invalidURL
    case emptyPlaylist

    var errorDescription: String? {
        switch self {
        case .invalidURL: return "播放列表包含无效的媒体地址"
        case .emptyPlaylist: return "播放列表为空或没有可下载的分片"
        }
    }
}

enum HLSParser {
    static func parse(_ text: String, baseURL: URL) throws -> HLSPlaylist {
        let normalizedText = text.replacingOccurrences(of: "\u{FEFF}", with: "")
        let lines = normalizedText.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard lines.first(where: { !$0.isEmpty }) == "#EXTM3U" else { throw HLSParserError.emptyPlaylist }

        var variants: [HLSVariant] = []
        var segments: [HLSSegment] = []
        var pendingVariant: [String: String]?
        var pendingDuration = 0.0
        var pendingRange: String?
        var currentKey: HLSKey?
        var currentMap: HLSMap?
        var mediaSequence = 0
        var nextSequence = 0
        var rangeEnds: [String: Int64] = [:]
        var isEndList = false
        var pendingDiscontinuity = false
        var isAdBreak = false
        var adBreakRemaining: Double?
        /// 广告插播的时长兜底：源站经常写 CUE-OUT 却不给秒数，或 DATERANGE 没有 DURATION，
        /// 以前这种标记会一直挂着把整片都标成广告。这里给一个分片数上限，到点自动解除。
        var adBreakRemainingSegments = 0

        for line in lines where !line.isEmpty {
            if line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                mediaSequence = Int(line.dropFirst("#EXT-X-MEDIA-SEQUENCE:".count)) ?? 0
                nextSequence = mediaSequence
            } else if line.hasPrefix("#EXT-X-STREAM-INF:") {
                pendingVariant = attributes(String(line.dropFirst("#EXT-X-STREAM-INF:".count)))
            } else if line.hasPrefix("#EXT-X-I-FRAME-STREAM-INF:") {
                let attrs = attributes(String(line.dropFirst("#EXT-X-I-FRAME-STREAM-INF:".count)))
                if let rawURL = attrs["URI"], let resolvedURL = URL(string: rawURL, relativeTo: baseURL)?.absoluteURL {
                    let variantURL = inheritingQuery(resolvedURL, from: baseURL)
                    let bandwidth = Int(attrs["AVERAGE-BANDWIDTH"] ?? attrs["BANDWIDTH"] ?? "0") ?? 0
                    variants.append(HLSVariant(url: variantURL, bandwidth: bandwidth, resolution: attrs["RESOLUTION"]))
                }
            } else if line.hasPrefix("#EXTINF:") {
                let raw = String(line.dropFirst("#EXTINF:".count)).components(separatedBy: ",").first ?? "0"
                pendingDuration = Double(raw) ?? 0
            } else if line.hasPrefix("#EXT-X-BYTERANGE:") {
                pendingRange = String(line.dropFirst("#EXT-X-BYTERANGE:".count))
            } else if line.hasPrefix("#EXT-X-KEY:") {
                let attrs = attributes(String(line.dropFirst("#EXT-X-KEY:".count)))
                let method = (attrs["METHOD"] ?? "NONE").uppercased()
                if method == "NONE" {
                    currentKey = nil
                } else {
                    let keyURL = attrs["URI"]
                        .flatMap { URL(string: $0, relativeTo: baseURL)?.absoluteURL }
                        .map { inheritingQuery($0, from: baseURL) }
                    let keyFormat = attrs["KEYFORMAT"] ?? "identity"
                    currentKey = HLSKey(method: method, url: keyURL, iv: attrs["IV"].flatMap(parseIV), keyFormat: keyFormat)
                }
            } else if line.hasPrefix("#EXT-X-MAP:") {
                let attrs = attributes(String(line.dropFirst("#EXT-X-MAP:".count)))
                guard let rawURI = attrs["URI"], let resolvedMap = URL(string: rawURI, relativeTo: baseURL)?.absoluteURL else {
                    throw HLSParserError.invalidURL
                }
                let mapURL = inheritingQuery(resolvedMap, from: baseURL)
                let range = attrs["BYTERANGE"].flatMap { parseRange($0, uri: mapURL.absoluteString, ends: &rangeEnds) }
                currentMap = HLSMap(url: mapURL, byteRange: range)
            } else if line.hasPrefix("#EXT-X-CUE-OUT") || line.hasPrefix("#EXT-X-SCTE35-OUT:") {
                isAdBreak = true
                let raw = line.split(separator: ":", maxSplits: 1).last.map(String.init) ?? ""
                let durationToken = raw.split(separator: ",").first.map(String.init) ?? ""
                adBreakRemaining = Double(durationToken)
                // 有明确时长给宽一点的硬上限（防时长写错，比如 9999 秒）；没时长就按 30 片兜底。
                adBreakRemainingSegments = adBreakRemaining == nil ? 30 : 60
            } else if line.hasPrefix("#EXT-X-CUE-IN") || line.hasPrefix("#EXT-X-SCTE35-IN:") {
                isAdBreak = false
                adBreakRemaining = nil
                adBreakRemainingSegments = 0
            } else if line.hasPrefix("#EXT-X-DATERANGE:") {
                let attrs = attributes(String(line.dropFirst("#EXT-X-DATERANGE:".count)))
                let marker = ((attrs["CLASS"] ?? "") + " " + (attrs["SCTE35-OUT"] ?? "")).lowercased()
                if marker.contains("ad") || marker.contains("interstitial") || marker.contains("splice") || attrs["SCTE35-OUT"] != nil {
                    isAdBreak = true
                    adBreakRemaining = Double(attrs["DURATION"] ?? attrs["PLANNED-DURATION"] ?? "")
                    adBreakRemainingSegments = adBreakRemaining == nil ? 30 : 60
                }
            } else if line == "#EXT-X-DISCONTINUITY" {
                pendingDiscontinuity = true
            } else if line == "#EXT-X-ENDLIST" {
                isEndList = true
            } else if !line.hasPrefix("#") {
                guard let resolvedURL = URL(string: line, relativeTo: baseURL)?.absoluteURL else {
                    throw HLSParserError.invalidURL
                }
                let mediaURL = inheritingQuery(resolvedURL, from: baseURL)
                if let attrs = pendingVariant {
                    let bandwidth = Int(attrs["AVERAGE-BANDWIDTH"] ?? attrs["BANDWIDTH"] ?? "0") ?? 0
                    variants.append(HLSVariant(
                        url: mediaURL,
                        bandwidth: bandwidth,
                        resolution: attrs["RESOLUTION"]
                    ))
                    pendingVariant = nil
                    continue
                }

                let range = pendingRange.flatMap { parseRange($0, uri: mediaURL.absoluteString, ends: &rangeEnds) }
                segments.append(HLSSegment(
                    id: segments.count,
                    sequence: nextSequence,
                    url: mediaURL,
                    duration: pendingDuration,
                    byteRange: range,
                    key: currentKey,
                    map: currentMap,
                    startsDiscontinuity: pendingDiscontinuity,
                    isAd: isAdBreak
                ))
                if let remaining = adBreakRemaining {
                    let nextRemaining = max(0, remaining - pendingDuration)
                    adBreakRemaining = nextRemaining
                    if nextRemaining <= 0 { isAdBreak = false; adBreakRemaining = nil; adBreakRemainingSegments = 0 }
                }
                // 没有时长（或时长写得太离谱）时按分片数兜底，避免整片被判成广告。
                if isAdBreak {
                    adBreakRemainingSegments -= 1
                    if adBreakRemainingSegments <= 0 {
                        isAdBreak = false
                        adBreakRemaining = nil
                    }
                }
                nextSequence += 1
                pendingDuration = 0
                pendingRange = nil
                pendingDiscontinuity = false
            }
        }

        if !variants.isEmpty {
            return HLSPlaylist(variants: variants.sorted { $0.bandwidth > $1.bandwidth }, segments: [], mediaSequence: mediaSequence, isEndList: isEndList)
        }
        guard !segments.isEmpty else { throw HLSParserError.emptyPlaylist }
        let markedSegments = markLikelyAdSegments(segments)
        return HLSPlaylist(variants: [], segments: markedSegments, mediaSequence: mediaSequence, isEndList: isEndList)
    }

    private static func markLikelyAdSegments(_ segments: [HLSSegment]) -> [HLSSegment] {
        // 只按“明确证据”判广告，不单凭 CDN/host 变化下结论——正文换 CDN 很常见。
        // 这里的两条证据都带互证：加密状态 + 目录身份 + 时长占比。
        let adTokens = ["advert", "/ad/", "/ads/", "preroll", "pre-roll", "vast", "commercial", "promo"]
        var adIndices = Set<Int>()
        for (index, segment) in segments.enumerated() {
            let address = segment.url.absoluteString.lowercased()
            if adTokens.contains(where: { address.contains($0) }) { adIndices.insert(index) }
        }
        guard segments.count > 1 else { return applying(adIndices, to: segments) }

        // 按 EXT-X-DISCONTINUITY 切块，逐块判定
        var blocks: [[Int]] = []
        for (index, segment) in segments.enumerated() {
            if segment.startsDiscontinuity || blocks.isEmpty { blocks.append([]) }
            blocks[blocks.count - 1].append(index)
        }
        func duration(_ block: [Int]) -> Double { block.reduce(0) { $0 + segments[$1].duration } }
        func encryptedFraction(_ block: [Int]) -> Double {
            guard !block.isEmpty else { return 0 }
            return Double(block.filter { segments[$0].key != nil }.count) / Double(block.count)
        }
        func signature(_ index: Int) -> String {
            let url = segments[index].url
            return (url.host ?? "") + url.deletingLastPathComponent().path
        }

        let total = segments.reduce(0) { $0 + $1.duration }
        if let body = blocks.max(by: { duration($0) < duration($1) }) {
            let bodySignature = body.first.map(signature) ?? ""
            let bodyEncrypted = encryptedFraction(body)
            for block in blocks where block.count >= 2 && block != body {
                let blockDuration = duration(block)
                let blockSignature = block.first.map(signature) ?? ""
                // 硬证据：整块明文，而正文是加密的——这类站的广告就是明文挂另一台 CDN
                if encryptedFraction(block) == 0, bodyEncrypted > 0.5 {
                    adIndices.formUnion(block)
                    continue
                }
                // 软证据：≤30 秒的短插播 + 目录身份不同 + 只占全长一小段
                if blockDuration <= 30, blockSignature != bodySignature, total >= blockDuration * 3 {
                    adIndices.formUnion(block)
                }
            }
        }
        return applying(adIndices, to: segments)
    }

    private static func applying(_ adIndices: Set<Int>, to segments: [HLSSegment]) -> [HLSSegment] {
        segments.enumerated().map { index, segment in
            HLSSegment(
                id: segment.id,
                sequence: segment.sequence,
                url: segment.url,
                duration: segment.duration,
                byteRange: segment.byteRange,
                key: segment.key,
                map: segment.map,
                startsDiscontinuity: segment.startsDiscontinuity,
                isAd: segment.isAd || adIndices.contains(index)
            )
        }
    }

    private static func attributes(_ source: String) -> [String: String] {
        var parts: [String] = []
        var current = ""
        var quoted = false
        for character in source {
            if character == "\"" { quoted.toggle() }
            if character == "," && !quoted {
                parts.append(current)
                current = ""
            } else {
                current.append(character)
            }
        }
        if !current.isEmpty { parts.append(current) }

        var result: [String: String] = [:]
        for part in parts {
            guard let equal = part.firstIndex(of: "=") else { continue }
            let key = String(part[..<equal]).trimmingCharacters(in: .whitespaces)
            var value = String(part[part.index(after: equal)...]).trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("\"") && value.hasSuffix("\"") && value.count >= 2 {
                value.removeFirst()
                value.removeLast()
            }
            result[key] = value
        }
        return result
    }

    /// 相对地址没带 query 且与播放列表同主机时，沿用播放列表的 query。
    /// 按 RFC 3986 解析相对引用会丢掉 base 的 query，而一些 CDN 把签名参数挂在播放列表 URL 上。
    /// 分片自身带 query 时不覆盖；跨主机一律不继承，避免把授权参数带到第三方主机。
    private static func inheritingQuery(_ url: URL, from base: URL) -> URL {
        guard url.query == nil,
              let query = base.query, !query.isEmpty,
              let baseHost = base.host?.lowercased(),
              let urlHost = url.host?.lowercased(),
              baseHost == urlHost else { return url }
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.percentEncodedQuery = query
        return components?.url ?? url
    }

    private static func parseRange(_ raw: String, uri: String, ends: inout [String: Int64]) -> HLSByteRange? {
        let values = raw.split(separator: "@", maxSplits: 1).compactMap { Int64($0) }
        guard let length = values.first, length > 0 else { return nil }
        let offset = values.count > 1 ? values[1] : (ends[uri] ?? 0)
        guard offset >= 0 else { return nil }
        ends[uri] = offset + length
        return HLSByteRange(length: length, offset: offset)
    }

    private static func parseIV(_ raw: String) -> Data? {
        var hex = raw.lowercased().replacingOccurrences(of: "0x", with: "")
        if hex.count > 32 { hex = String(hex.suffix(32)) }
        if hex.count % 2 == 1 { hex = "0" + hex }
        if hex.count < 32 { hex = String(repeating: "0", count: 32 - hex.count) + hex }
        var bytes = [UInt8]()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let value = UInt8(hex[index..<next], radix: 16) else { return nil }
            bytes.append(value)
            index = next
        }
        return Data(bytes)
    }
}
