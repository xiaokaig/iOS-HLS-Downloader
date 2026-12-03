import Foundation
import Combine
import UIKit

struct PublishedAppVersion {
    let version: String
    let build: Int
    let releaseNotes: String
    let otaUrl: String
    /// 已签名 IPA 的直链；更新源没给就是 nil，此时只能走 OTA。
    let ipaUrl: String?
    let publishedAt: String?
}

@MainActor
final class AppUpdateService: ObservableObject {
    @Published private(set) var latest: PublishedAppVersion?
    @Published private(set) var isChecking = false
    @Published private(set) var isDownloading = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var status = "点击按钮检查最新版本"

    /// 每次发版 CI 都会覆盖这个固定名字的 GitHub Release 资产，
    /// 所以未签名包的地址是稳定的，朋友拿到链接就能自签安装。
    static let unsignedPackageURL =
        "https://github.com/xiaokaig/iOS-HLS-Downloader/releases/download/unsigned-latest/HLSDownloader-unsigned.ipa"

    /// 自己 ad-hoc 包的 Team ID。被签名工具重签过的包这里读不到它，
    /// 那种设备走 OTA 一定装不上，只能下载 IPA 再交给签名工具。
    private static let officialTeamID = "H36U2JZ699"

    /// true = 这份 App 是自己的签名包，OTA 能装：保持原来的「点一下直接更新」。
    /// false = 被第三方重签（朋友那台），只能下载 + 分享。
    static let isOfficialTeamBuild: Bool = {
        guard let path = Bundle.main.path(forResource: "embedded", ofType: "mobileprovision"),
              let data = FileManager.default.contents(atPath: path),
              let text = String(data: data, encoding: .isoLatin1),
              let start = text.range(of: "<?xml"),
              let end = text.range(of: "</plist>") else {
            // 没有描述文件（TrollStore / 越狱环境）也不可能是 OTA 包。
            return false
        }
        let xml = String(text[start.lowerBound..<end.upperBound])
        guard let xmlData = xml.data(using: .utf8),
              let plist = try? PropertyListSerialization.propertyList(from: xmlData, format: nil),
              let dict = plist as? [String: Any],
              let teams = dict["TeamIdentifier"] as? [String] else {
            return false
        }
        return teams.contains(officialTeamID)
    }()

    var canInstallViaOTA: Bool { Self.isOfficialTeamBuild }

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
            let ipaURL = string(["ipa", "ipaUrl", "ipa_url", "downloadUrl", "download_url"])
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
                releaseNotes: notes, otaUrl: ota, ipaUrl: ipaURL, publishedAt: publishedAt)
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

    /// 可下载的已签名包地址；更新源只给了 OTA 时这里是 nil。
    var signedPackageURL: String? {
        guard let raw = latest?.ipaUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return nil }
        return raw
    }

    /// 把 IPA 拉到本机「下载」目录，返回文件地址交给系统分享面板，
    /// 由用户选「轻松签」之类的自签工具或存到「文件」。
    func downloadPackage(unsigned: Bool) async -> URL? {
        guard !isDownloading else { return nil }
        let raw = unsigned ? Self.unsignedPackageURL : (signedPackageURL ?? "")
        guard let url = URL(string: raw), url.scheme?.lowercased() == "https" else {
            errorMessage = unsigned ? "未签名包地址不可用" : "这个更新源没有安装包直链，只能走 OTA"
            return nil
        }
        isDownloading = true
        errorMessage = nil
        status = unsigned ? "正在下载未签名包…" : "正在下载安装包…"
        defer { isDownloading = false }

        do {
            var request = URLRequest(url: url, timeoutInterval: 300)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.setValue("iOS-HLS-Downloader updater", forHTTPHeaderField: "User-Agent")
            let (temp, response) = try await URLSession.shared.download(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw URLError(.badServerResponse)
            }
            let size = ((try? FileManager.default.attributesOfItem(atPath: temp.path))?[.size] as? NSNumber)?.intValue ?? 0
            guard size > 1_000_000 else { throw URLError(.zeroByteResource) }

            let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Downloads", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let name: String
            if unsigned {
                name = "HLSDownloader-unsigned.ipa"
            } else {
                name = "HLSDownloader-\(latest?.version ?? currentVersion)-\(latest?.build ?? currentBuild).ipa"
            }
            let destination = folder.appendingPathComponent(name)
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: temp, to: destination)
            status = "安装包已保存到「下载」"
            AppDiagnostics.shared.log("UPDATE", "下载安装包 \(name) \(size) 字节")
            return destination
        } catch {
            errorMessage = "下载失败：\(error.localizedDescription)"
            status = "下载失败"
            return nil
        }
    }
}
