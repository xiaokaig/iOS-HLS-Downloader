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

    private let manifestURL = URL(string: "https://alist.xiaokaig.top/d/iOS-HLS-Downloader/latest.json")!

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

    func checkForUpdates() async {
        guard !isChecking else { return }
        isChecking = true
        errorMessage = nil
        defer { isChecking = false }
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
