import Foundation
import Combine
import UIKit

struct PublishedAppVersion {
    let version: String
    let build: Int
    let releaseNotes: String
    let otaUrl: String
    let publishedAt: String?
}

@MainActor
final class AppUpdateService: ObservableObject {
    @Published private(set) var latest: PublishedAppVersion?
    @Published private(set) var isChecking = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var status = "点击按钮检查最新版本"

    /// 更新源由构建期注入（Info.plist 的 UpdateManifestURL），源码里不带任何私有地址。
    /// 为空表示这个构建没有内置更新源：检查按钮置灰，仍允许在「检查更新」页手填地址覆盖。
    private static let bundledManifestURL: String? = {
        guard let raw = Bundle.main.object(forInfoDictionaryKey: "UpdateManifestURL") as? String else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // 工程里没传这个变量时，Info.plist 可能留下未展开的 $(UPDATE_MANIFEST_URL)。
        guard !trimmed.isEmpty, !trimmed.hasPrefix("$(") else { return nil }
        return trimmed
    }()

    private var manifestURL: URL? {
        let override = (UserDefaults.standard.string(forKey: "updateManifestURLOverride") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !override.isEmpty, let url = URL(string: override) { return url }
        guard let bundled = Self.bundledManifestURL else { return nil }
        return URL(string: bundled)
    }

    /// 没有内置源也没手填时，检查按钮要置灰，避免点了发一个无效请求。
    var isUpdateConfigured: Bool { manifestURL != nil }

    var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "未知"
    }
    var currentBuild: Int {
        Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0") ?? 0
    }
    var hasUpdate: Bool {
        guard let latest else { return false }
        return latest.build > currentBuild
    }

    /// latest.json 的 publishedAt 是 UTC（形如 2026-11-29T18:43:39.138809+00:00），
    /// 界面统一按北京时间显示；解析不出来时原样返回，不让这一行变空。
    var publishedAtText: String? {
        guard let raw = latest?.publishedAt?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return nil }
        guard let date = Self.parseISO8601(raw) else { return raw }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.string(from: date)
    }

    private static func parseISO8601(_ raw: String) -> Date? {
        let withFractionalSeconds = ISO8601DateFormatter()
        withFractionalSeconds.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFractionalSeconds.date(from: raw) { return date }

        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        if let date = plain.date(from: raw) { return date }

        // ISO8601DateFormatter 对小数秒位数敏感，六位小数（服务端格式）先裁到三位再试。
        if let normalized = normalizeFractionalSeconds(raw),
           let date = withFractionalSeconds.date(from: normalized) {
            return date
        }
        return nil
    }

    private static func normalizeFractionalSeconds(_ raw: String) -> String? {
        guard let dot = raw.firstIndex(of: ".") else { return nil }
        let start = raw.index(after: dot)
        guard let end = raw[start...].firstIndex(where: { $0 == "+" || $0 == "-" || $0 == "Z" }) else { return nil }
        let fraction = raw[start..<end]
        guard !fraction.isEmpty, fraction.allSatisfy({ $0.isNumber }) else { return nil }
        let padded = String((fraction + "000").prefix(3))
        return String(raw[..<start]) + padded + String(raw[end...])
    }

    func checkForUpdates() async {
        guard !isChecking else { return }
        isChecking = true
        errorMessage = nil
        defer { isChecking = false }
        guard let manifestURL else {
            status = "未配置更新源，可在下方手动填写"
            return
        }
        do {
            var request = URLRequest(url: manifestURL)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.timeoutInterval = 20
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw URLError(.badServerResponse)
            }
            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw URLError(.cannotParseResponse)
            }
            let payload = root["latest"] as? [String: Any] ?? root
            func string(_ keys: [String]) -> String? {
                for key in keys {
                    if let value = payload[key] as? String, !value.isEmpty { return value }
                }
                return nil
            }
            let buildValue = payload["build"] ?? payload["versionCode"]
            let remoteBuild = (buildValue as? Int) ?? (buildValue as? String).flatMap(Int.init)
            guard let remoteBuild, remoteBuild > 0 else { throw URLError(.cannotParseResponse) }

            let version = string(["version", "shortVersion"]) ?? "1.0.0"
            let notes = string(["releaseNotes", "release_notes", "notes"]) ?? ""
            let publishedAt = string(["publishedAt", "published_at"])
            var ota = string(["otaUrl", "ota_url"])
            if ota == nil, let manifest = string(["manifest", "manifestUrl", "manifest_url"]) {
                var components = URLComponents()
                components.scheme = "https"
                components.host = "ota-placeholder.invalid"
                components.queryItems = [URLQueryItem(name: "url", value: manifest)]
                if let query = components.percentEncodedQuery {
                    ota = "itms-services://?action=download-manifest&\(query)"
                }
            }
            guard let ota, URL(string: ota)?.scheme?.lowercased() == "itms-services" else {
                throw URLError(.cannotParseResponse)
            }
            latest = PublishedAppVersion(version: version, build: remoteBuild,
                releaseNotes: notes, otaUrl: ota, publishedAt: publishedAt)
            status = "检查完成"
        } catch {
            errorMessage = "检查更新失败：\(error.localizedDescription)"
            status = "检查失败"
        }
    }

    func openOTA() {
        guard hasUpdate, let latest, let url = URL(string: latest.otaUrl) else { return }
        UIApplication.shared.open(url)
    }
}
