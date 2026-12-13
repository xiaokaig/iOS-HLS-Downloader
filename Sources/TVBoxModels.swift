import Foundation
import AVFoundation

struct TVBoxSite: Identifiable, Hashable, Codable, Sendable {
    let id: String
    let name: String
    let api: String
    let type: Int
    let searchable: Bool
    let extDescription: String

    var typeName: String {
        switch type {
        case 0: return "XML CMS"
        case 1: return "JSON CMS"
        case 3: return "Spider"
        case 4: return "扩展 API"
        default: return "未知类型（\(type)）"
        }
    }

    var compatibilityDescription: String {
        switch type {
        case 0, 1: return "支持标准 CMS 搜索、详情与直链播放"
        case 3: return "暂不执行 Spider"
        case 4: return "暂不执行扩展 API"
        default: return "暂不支持此类型"
        }
    }
}

struct TVBoxParsedSource: Codable {
    let title: String
    let siteCount: Int
    let sites: [TVBoxSite]
    let parseCount: Int
    let liveCount: Int
    let spiderReference: String?
}

struct TVBoxCategory: Identifiable, Hashable {
    let id: String
    let name: String
}

struct TVBoxVideo: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let imageURL: String
    let remarks: String
    let content: String
}

struct TVBoxEpisode: Identifiable, Hashable, Codable {
    let id: String
    let name: String
    let url: String
}

struct TVBoxPlaySource: Identifiable, Hashable, Codable {
    let id: String
    let name: String
    let episodes: [TVBoxEpisode]
}

struct TVBoxPlayback: Identifiable, Hashable, Codable {
    let videoTitle: String
    let sourceName: String
    let episodeName: String
    let url: URL
    let playSources: [TVBoxPlaySource]
    let selectedSourceID: String
    let selectedEpisodeID: String
    /// 来自哪个影视源（站点），播放历史按它隔离；老记录没有这个字段。
    var siteName: String? = nil
    var siteID: String? = nil

    var id: String { url.absoluteString }
}

@MainActor
final class TVBoxPlaybackPreloader {
    static let shared = TVBoxPlaybackPreloader()
    private var assets: [String: AVURLAsset] = [:]
    private var preloadTasks: [String: Task<Void, Never>] = [:]

    func asset(for url: URL) -> AVURLAsset {
        let key = url.absoluteString
        if let cached = assets[key] { return cached }
        let asset = AVURLAsset(url: url)
        assets[key] = asset
        if assets.count > 12, let oldest = assets.keys.first(where: { $0 != key }) {
            assets.removeValue(forKey: oldest)
            preloadTasks.removeValue(forKey: oldest)?.cancel()
        }
        return asset
    }

    func preload(_ url: URL) {
        guard !url.isFileURL else { return }
        let key = url.absoluteString
        guard preloadTasks[key] == nil else { return }
        let asset = asset(for: url)
        preloadTasks[key] = Task {
            do {
                _ = try await asset.load(.isPlayable)
                AppDiagnostics.shared.log("TVBOX", "播放预加载完成 url=\(AppDiagnostics.safeURL(url))")
            } catch {
                AppDiagnostics.shared.log("TVBOX", "播放预加载未完成 url=\(AppDiagnostics.safeURL(url)) error=\(error.localizedDescription)")
            }
            preloadTasks[key] = nil
        }
    }
}

struct TVBoxVideoDetail {
    let video: TVBoxVideo
    let playSources: [TVBoxPlaySource]
}

enum TVBoxSourceError: LocalizedError {
    case invalidURL
    case httpStatus(Int)
    case responseTooLarge
    case invalidJSON
    case missingSites
    case unsupportedSite
    case emptyKeyword
    case invalidResponse
    case noPlayableAddress

    var errorDescription: String? {
        switch self {
        case .invalidURL: return "请输入有效的 HTTP 或 HTTPS JSON 源地址。"
        case .httpStatus(let code): return "站点返回 HTTP \(code)。"
        case .responseTooLarge: return "源文件或接口响应超过 10 MB，已停止读取。"
        case .invalidJSON: return "响应不是有效的 JSON 或 XML CMS 数据。"
        case .missingSites: return "JSON 中没有找到 sites 站点列表。"
        case .unsupportedSite: return "该站点类型暂不支持搜索，请选择 XML CMS 或 JSON CMS 站点。"
        case .emptyKeyword: return "请输入要搜索的影视名称。"
        case .invalidResponse: return "站点没有返回可识别的影视列表。"
        case .noPlayableAddress: return "该集没有可直接播放的 HTTP/HTTPS 地址。"
        }
    }
}

enum TVBoxSourceParser {
    /// 有些源文件在 JSON 前写了 // 说明行或 /* */ 注释，严格 JSON 解析会直接失败。
    static func jsonPayload(from data: Data) -> Data? {
        guard var text = String(data: data, encoding: .utf8) else { return nil }
        text = text.replacingOccurrences(of: "\u{FEFF}", with: "")
        if text.contains("//") || text.contains("/*") {
            let kept = text.components(separatedBy: .newlines).filter { line in
                !line.trimmingCharacters(in: .whitespaces).hasPrefix("//")
            }
            text = kept.joined(separator: "\n")
            if text.components(separatedBy: .newlines).contains(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("/*") }) {
                while let start = text.range(of: "/*"),
                      let end = text.range(of: "*/", range: start.upperBound..<text.endIndex) {
                    text.removeSubrange(start.lowerBound..<end.upperBound)
                }
            }
        }
        let candidates = [text.firstIndex(of: "{"), text.firstIndex(of: "[")].compactMap { $0 }
        guard let first = candidates.min() else { return nil }
        return String(text[first...]).data(using: .utf8)
    }

    static func parse(_ data: Data, baseURL: URL) throws -> TVBoxParsedSource {
        guard data.count <= 10 * 1024 * 1024 else { throw TVBoxSourceError.responseTooLarge }
        guard let payload = jsonPayload(from: data),
              let root = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else {
            throw TVBoxSourceError.invalidJSON
        }
        guard let rawSites = root["sites"] as? [[String: Any]] else {
            throw TVBoxSourceError.missingSites
        }
        let sites = rawSites.enumerated().map { index, raw -> TVBoxSite in
            let name = (raw["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let api = (raw["api"] as? String) ?? ""
            let type = (raw["type"] as? Int) ?? Int((raw["type"] as? String) ?? "") ?? -1
            let key = (raw["key"] as? String) ?? (raw["id"] as? String) ?? "\(index)-\(name ?? "site")"
            let resolvedAPI = api.isEmpty ? "" : (URL(string: api, relativeTo: baseURL)?.absoluteURL.absoluteString ?? api)
            let ext = raw["ext"] as? String
            return TVBoxSite(
                id: key,
                name: (name?.isEmpty == false ? name! : "未命名站点"),
                api: resolvedAPI,
                type: type,
                searchable: (raw["searchable"] as? Bool) ?? true,
                extDescription: ext.map { String($0.prefix(120)) } ?? ""
            )
        }
        return TVBoxParsedSource(
            title: (root["name"] as? String) ?? baseURL.host ?? "TVBox 源",
            siteCount: sites.count,
            sites: sites,
            parseCount: (root["parses"] as? [[String: Any]])?.count ?? 0,
            liveCount: (root["lives"] as? [[String: Any]])?.count ?? 0,
            spiderReference: root["spider"] as? String
        )
    }

    static func fetch(_ address: String) async throws -> (TVBoxParsedSource, URL) {
        guard let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else {
            throw TVBoxSourceError.invalidURL
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 25
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw TVBoxSourceError.invalidJSON }
        guard (200..<300).contains(http.statusCode) else { throw TVBoxSourceError.httpStatus(http.statusCode) }
        return (try parse(data, baseURL: http.url ?? url), http.url ?? url)
    }
}

enum TVBoxAPIClient {
    struct CatalogResult {
        let categories: [TVBoxCategory]
        let videos: [TVBoxVideo]
    }

    /// - Parameter preferRichFields: 探测分类是否为空时关掉，省掉一次「先 videolist 再 detail」的往返。
    /// - Parameter includeCategories: 切分类时不必再要一遍分类表，跳过那次 `ac=list` 补偿，
    ///   否则有的站每次切分类都要多跑一次全量列表，感觉像点了没反应。
    static func catalog(
        site: TVBoxSite,
        categoryID: String?,
        page: Int = 1,
        preferRichFields: Bool = true,
        includeCategories: Bool = true
    ) async throws -> CatalogResult {
        guard site.type == 0 || site.type == 1 else { throw TVBoxSourceError.unsupportedSite }
        var pageQuery: [(String, String)] = [("pg", String(max(1, page)))]
        if let categoryID, !categoryID.isEmpty { pageQuery.append(("t", categoryID)) }

        // 采集站的 ac=list 只回精简字段，没有 vod_pic，列表页会是一排灰块；
        // 先试 ac=videolist（一般带海报），拿不到再退回 ac=list。
        if preferRichFields,
           let rich = try? await request(site: site, parameters: [("ac", "videolist")] + pageQuery),
           let richVideos = try? decodeVideos(rich), !richVideos.isEmpty {
            // 不少采集站的 videolist 只给 data.list，不给 class；分类缺失时补一次 list 专拿分类，
            // 否则片单页会显示“该站点未提供分类”，切不了分类。
            var categories = includeCategories ? decodeCategories(rich) : []
            if includeCategories, categories.isEmpty,
               let listData = try? await request(site: site, parameters: [("ac", "list")] + pageQuery) {
                categories = decodeCategories(listData)
            }
            return CatalogResult(
                categories: categories,
                videos: await fillMissingPosters(site: site, videos: richVideos)
            )
        }

        let data = try await request(site: site, parameters: [("ac", "list")] + pageQuery)
        let videos = (try? decodeVideos(data)) ?? []
        let resolved = preferRichFields ? await fillMissingPosters(site: site, videos: videos) : videos
        return CatalogResult(categories: includeCategories ? decodeCategories(data) : [], videos: resolved)
    }

    /// ac=list 不带海报，按 id 批量补一次详情。补不到就保持占位，列表照常显示。
    /// 带时间预算：补图只是锦上添花，不能让它把整个列表页卡住几秒。
    private static func fillMissingPosters(
        site: TVBoxSite,
        videos: [TVBoxVideo],
        budget: UInt64 = 1_200_000_000
    ) async -> [TVBoxVideo] {
        let missingIDs = videos.filter { $0.imageURL.isEmpty && !$0.id.isEmpty }.prefix(20).map(\.id)
        guard !missingIDs.isEmpty else { return videos }
        let fetched: [String: String]? = await withTaskGroup(of: [String: String]?.self) { group in
            group.addTask {
                guard let data = try? await Self.request(site: site, parameters: [("ac", "detail"), ("ids", missingIDs.joined(separator: ","))]),
                      let records = try? Self.decodeRecords(data) else { return nil }
                var posters: [String: String] = [:]
                for record in records {
                    let id = Self.string(record, keys: ["vod_id", "id", "video_id"])
                    let pic = Self.string(record, keys: ["vod_pic", "pic", "cover", "image"])
                    if !id.isEmpty, !pic.isEmpty { posters[id] = pic }
                }
                return posters
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: budget)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        guard let posters = fetched, !posters.isEmpty else { return videos }
        return videos.map { video in
            guard video.imageURL.isEmpty, let pic = posters[video.id] else { return video }
            return TVBoxVideo(id: video.id, name: video.name, imageURL: pic, remarks: video.remarks, content: video.content)
        }
    }

    /// 只判定分类里有没有片单：成功且返回 0 条才算空，网络/解析失败返回 nil 表示“不知道”。
    static func categoryIsEmpty(site: TVBoxSite, categoryID: String) async -> Bool? {
        do {
            let result = try await catalog(site: site, categoryID: categoryID, page: 1, preferRichFields: false)
            return result.videos.isEmpty
        } catch {
            return nil
        }
    }

    static func search(site: TVBoxSite, keyword: String, page: Int = 1) async throws -> [TVBoxVideo] {
        guard site.type == 0 || site.type == 1 else { throw TVBoxSourceError.unsupportedSite }
        let term = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { throw TVBoxSourceError.emptyKeyword }
        let data = try await request(site: site, parameters: [("ac", "videolist"), ("wd", term), ("pg", String(max(1, page)))])
        return try decodeVideos(data)
    }

    static func detail(site: TVBoxSite, video: TVBoxVideo) async throws -> TVBoxVideoDetail {
        guard site.type == 0 || site.type == 1 else { throw TVBoxSourceError.unsupportedSite }
        let data = try await request(site: site, parameters: [("ac", "detail"), ("ids", video.id)])
        let records = (try? decodeRecords(data)) ?? []
        let resolvedVideo = records.first.flatMap(makeVideo) ?? video

        // JSON CMS：vod_play_from / vod_play_url 用 $$$ 和 # 分隔。
        var sources: [TVBoxPlaySource] = []
        if let record = records.first {
            let from = string(record, keys: ["vod_play_from", "play_from", "vod_playfrom"])
            let rawURLs = string(record, keys: ["vod_play_url", "play_url", "vod_playurl"])
            if !rawURLs.isEmpty {
                let sourceNames = from.components(separatedBy: "$$$")
                sources = rawURLs.components(separatedBy: "$$$").enumerated().compactMap { index, raw in
                    let name = index < sourceNames.count && !sourceNames[index].isEmpty ? sourceNames[index] : "线路 \(index + 1)"
                    return makePlaySource(name: name, raw: raw, index: index)
                }.filter { !$0.episodes.isEmpty }
            }
        }
        // XML CMS（MacCMS）：线路在 <dl><dd flag="线路名">第1集$地址#…</dd></dl> 里。
        if sources.isEmpty {
            sources = xmlPlaySources(data)
        }
        guard !sources.isEmpty else { throw TVBoxSourceError.invalidResponse }
        return TVBoxVideoDetail(video: resolvedVideo, playSources: sources)
    }

    private static func makePlaySource(name: String, raw: String, index: Int) -> TVBoxPlaySource {
        let decoded = raw.replacingOccurrences(of: "\r", with: "")
        let episodes = decoded.components(separatedBy: "#").enumerated().compactMap { episodeIndex, item -> TVBoxEpisode? in
            let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let parts = trimmed.components(separatedBy: "$")
            guard let address = parts.last?.trimmingCharacters(in: .whitespacesAndNewlines),
                  ["http", "https"].contains(URL(string: address)?.scheme?.lowercased() ?? "") else { return nil }
            let episodeName = parts.count > 1 ? parts.dropLast().joined(separator: "$") : "第 \(episodeIndex + 1) 集"
            return TVBoxEpisode(id: "\(index)-\(episodeIndex)-\(address)", name: episodeName, url: address)
        }
        return TVBoxPlaySource(id: "\(index)-\(name)", name: name, episodes: episodes)
    }

    /// 解析 XML CMS 的播放线路；带 flag 的 dd 优先，没有 flag 时按单线路处理。
    static func xmlPlaySources(_ data: Data) -> [TVBoxPlaySource] {
        guard let text = xmlText(data) else { return [] }
        let flagged = regexMatches(pattern: "<dd[^>]*flag=[\"']([^\"']*)[\"'][^>]*>(.*?)</dd>", in: text)
        var sources: [TVBoxPlaySource] = []
        for (index, groups) in flagged.enumerated() {
            let name = decodeEntities(groups[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            let raw = decodeEntities(stripCDATA(groups[2]))
            let source = makePlaySource(name: name.isEmpty ? "线路 \(index + 1)" : name, raw: raw, index: index)
            if !source.episodes.isEmpty { sources.append(source) }
        }
        if !sources.isEmpty { return sources }

        let bare = regexMatches(pattern: "<dd[^>]*>(.*?)</dd>", in: text)
        for (index, groups) in bare.enumerated() {
            let raw = decodeEntities(stripCDATA(groups[1]))
            let source = makePlaySource(name: "线路 \(index + 1)", raw: raw, index: index)
            if !source.episodes.isEmpty { sources.append(source) }
        }
        return sources
    }

    static func xmlCategories(_ data: Data) -> [TVBoxCategory] {
        guard let text = xmlText(data) else { return [] }
        return regexMatches(pattern: "<ty[^>]*id=[\"']([^\"']*)[\"'][^>]*>([^<]*)</ty>", in: text).enumerated().compactMap { index, groups in
            let name = decodeEntities(groups[2]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return nil }
            let id = groups[1].trimmingCharacters(in: .whitespacesAndNewlines)
            return TVBoxCategory(id: id.isEmpty ? String(index + 1) : id, name: name)
        }
    }

    private static func xmlText(_ data: Data) -> String? {
        if let text = String(data: data, encoding: .utf8) { return text }
        if let text = String(data: data, encoding: .isoLatin1) { return text }
        return nil
    }

    private static func stripCDATA(_ value: String) -> String {
        value.replacingOccurrences(of: "<![CDATA[", with: "")
            .replacingOccurrences(of: "]]>", with: "")
    }

    private static func decodeEntities(_ value: String) -> String {
        var result = stripCDATA(value)
        let pairs = [("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&apos;", "'"), ("&nbsp;", " "), ("&amp;", "&")]
        for (entity, replacement) in pairs {
            result = result.replacingOccurrences(of: entity, with: replacement)
        }
        return result
    }

    private static func regexMatches(pattern: String, in text: String) -> [[String]] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators, .caseInsensitive]) else { return [] }
        let full = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.matches(in: text, options: [], range: full).map { match in
            (0..<match.numberOfRanges).map { index in
                guard index < match.numberOfRanges,
                      let range = Range(match.range(at: index), in: text) else { return "" }
                return String(text[range])
            }
        }
    }

    private static func request(site: TVBoxSite, parameters: [(String, String)]) async throws -> Data {
        guard var components = URLComponents(string: site.api),
              ["http", "https"].contains(components.scheme?.lowercased() ?? ""),
              components.host != nil else { throw TVBoxSourceError.invalidURL }
        let replacedNames = Set(parameters.map { $0.0 })
        let retained = (components.queryItems ?? []).filter { !replacedNames.contains($0.name) }
        components.queryItems = retained + parameters.map { URLQueryItem(name: $0.0, value: $0.1) }
        guard let url = components.url else { throw TVBoxSourceError.invalidURL }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue("application/json, text/xml, application/xml, */*", forHTTPHeaderField: "Accept")
        request.setValue("HLSDownloader/1.0", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw TVBoxSourceError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else { throw TVBoxSourceError.httpStatus(http.statusCode) }
        guard data.count <= 10 * 1024 * 1024 else { throw TVBoxSourceError.responseTooLarge }
        return data
    }

    private static func decodeCategories(_ data: Data) -> [TVBoxCategory] {
        if let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let dataObject = root["data"] as? [String: Any]
            let raw = (root["class"] as? [[String: Any]]) ?? (dataObject?["class"] as? [[String: Any]]) ?? []
            let categories = raw.enumerated().compactMap { index, item -> TVBoxCategory? in
                let id = stringValue(item["type_id"] ?? item["id"] ?? item["typeId"])
                let name = stringValue(item["type_name"] ?? item["name"] ?? item["typeName"])
                guard !name.isEmpty else { return nil }
                return TVBoxCategory(id: id.isEmpty ? String(index + 1) : id, name: name)
            }
            if !categories.isEmpty { return categories }
        }
        // XML CMS：<class><ty id="1">电影</ty>…</class>
        return xmlCategories(data)
    }

    private static func decodeVideos(_ data: Data) throws -> [TVBoxVideo] {
        try decodeRecords(data).compactMap(makeVideo)
    }

    private static func decodeRecords(_ data: Data) throws -> [[String: String]] {
        if let object = try? JSONSerialization.jsonObject(with: data),
           let records = jsonRecords(object), !records.isEmpty {
            return records.map { item in
                var result: [String: String] = [:]
                for (key, value) in item { result[key.lowercased()] = stringValue(value) }
                return result
            }
        }
        let parser = TVBoxXMLVideoParser(data: data)
        if let records = parser.parse(), !records.isEmpty { return records }
        throw TVBoxSourceError.invalidResponse
    }

    private static func jsonRecords(_ object: Any) -> [[String: Any]]? {
        if let root = object as? [String: Any] {
            if let list = root["list"] as? [[String: Any]], !list.isEmpty { return list }
            if let data = root["data"] as? [String: Any],
               let list = data["list"] as? [[String: Any]], !list.isEmpty { return list }
            if let data = root["data"] as? [[String: Any]], !data.isEmpty { return data }
            if root["vod_id"] != nil || root["id"] != nil { return [root] }
        }
        if let array = object as? [[String: Any]], !array.isEmpty { return array }
        return nil
    }

    private static func makeVideo(_ record: [String: String]) -> TVBoxVideo? {
        let id = string(record, keys: ["vod_id", "id", "video_id"])
        let name = string(record, keys: ["vod_name", "name", "title"])
        guard !id.isEmpty || !name.isEmpty else { return nil }
        return TVBoxVideo(
            id: id.isEmpty ? name : id,
            name: name.isEmpty ? "未命名影视" : name,
            imageURL: string(record, keys: ["vod_pic", "pic", "cover", "image"]),
            remarks: string(record, keys: ["vod_remarks", "remarks", "note", "state"]),
            content: string(record, keys: ["vod_content", "content", "description", "des"])
        )
    }

    private static func string(_ record: [String: String], keys: [String]) -> String {
        for key in keys {
            if let value = record[key], !value.isEmpty { return value }
        }
        return ""
    }

    private static func stringValue(_ value: Any?) -> String {
        guard let value else { return "" }
        if let value = value as? String { return value }
        if let value = value as? NSNumber { return value.stringValue }
        return ""
    }
}

private final class TVBoxXMLVideoParser: NSObject, XMLParserDelegate {
    private let data: Data
    private var records: [[String: String]] = []
    private var current: [String: String]?
    private var currentKey: String?
    private var text = ""

    init(data: Data) { self.data = data }

    func parse() -> [[String: String]]? {
        let parser = XMLParser(data: data)
        parser.delegate = self
        parser.shouldResolveExternalEntities = false
        return parser.parse() ? records : nil
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let key = elementName.lowercased()
        if key == "video" { current = [:] }
        if current != nil {
            currentKey = key
            text = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if currentKey != nil { text += string }
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        if currentKey != nil, let value = String(data: CDATABlock, encoding: .utf8) {
            text += value
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let key = elementName.lowercased()
        if key == "video", let current {
            records.append(current)
            self.current = nil
            currentKey = nil
            text = ""
            return
        }
        if current != nil, let currentKey {
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty, var record = current {
                record[currentKey] = value
                current = record
            }
        }
        currentKey = nil
        text = ""
    }
}
