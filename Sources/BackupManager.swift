import Foundation
import UIKit

/// 用户配置的备份与恢复：把白名单里的 UserDefaults 打成一份 plist，
/// 交给 AList 模块上传；恢复时读回来逐键写回。
enum BackupManager {
    static let formatVersion = 1
    /// AList 上的固定子目录，和视频分开存。
    static let folderName = "HLSBackup"

    /// 只备份“配置”，不备份各种缓存和临时 UI 状态。
    static let userDefaultsKeys: [String] = [
        "adBlockBuiltinEnabled", "adBlockFullRules", "adBlockResourceRulesEnabled", "adBlockSummary",
        "adRedirectBlockingEnabled", "adRulesAutoUpdate",
        "alistBaseURL", "alistChooseDirectoryOnUpload", "alistTargetDirectory", "alistUsername",
        "browserBookmarks.v1", "browserTabs.v1", "browserActiveTab.v1", "browserZoomLevel",
        "browserCustomHomeURL", "browserHomePage", "browserHomeShortcuts",
        "browserMenuDownloadOrder", "browserMenuRecordOrder", "defaultSearchEngine",
        "hlsDeleteSourceAfterDownload", "hlsDownloadStripMarkedAds", "hlsSniffingEnabled", "hlsStripMarkedAds",
        "popupBlockingEnabled", "restoreTabsOnLaunch",
        "reader.comic.catalog", "reader.comic.recent", "reader.fontSize", "reader.lastBookID",
        "reader.tab", "reader.theme",
        "tvboxAggregateSearch", "tvboxCurrentSourceAddress", "tvboxHideEmptyCategories",
        "tvboxSourceHistory", "tvboxPlaybackHistory",
        "updateManifestURLOverride", "uploadedFileURLs.v1",
        "videoSniffBlacklistedHosts", "videoSniffingEnabled"
    ]

    /// 每本书一个键的进度存在 `reader.position.<bookID>`，按前缀收集。
    static let userDefaultsPrefixes: [String] = ["reader.position."]

    enum BackupError: LocalizedError {
        case empty
        case invalidFile

        var errorDescription: String? {
            switch self {
            case .empty: return "没有可备份的配置"
            case .invalidFile: return "备份文件格式不对"
            }
        }
    }

    static func fileName(for date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return "hls-backup-\(formatter.string(from: date)).plist"
    }

    /// 生成备份文件，写到临时目录，返回文件地址与条目数。
    static func makeBackupFile() throws -> (url: URL, count: Int) {
        let defaults = UserDefaults.standard
        var stored: [String: Any] = [:]
        for key in userDefaultsKeys {
            if let value = defaults.object(forKey: key) {
                stored[key] = value
            }
        }
        for (key, value) in defaults.dictionaryRepresentation()
        where userDefaultsPrefixes.contains(where: { key.hasPrefix($0) }) {
            stored[key] = value
        }
        guard !stored.isEmpty else { throw BackupError.empty }

        let payload: [String: Any] = [
            "version": formatVersion,
            "createdAt": Date(),
            "device": UIDevice.current.name,
            "defaults": stored
        ]
        guard PropertyListSerialization.propertyList(payload, isValidFor: .binary) else {
            throw BackupError.invalidFile
        }
        let data = try PropertyListSerialization.data(fromPropertyList: payload, format: .binary, options: 0)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(fileName())
        try data.write(to: url, options: .atomic)
        return (url, stored.count)
    }

    /// 把备份内容写回 UserDefaults，返回恢复的条目数。
    static func restore(data: Data) throws -> Int {
        guard let object = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let payload = object as? [String: Any],
              let version = payload["version"] as? Int,
              version <= formatVersion,
              let stored = payload["defaults"] as? [String: Any] else {
            throw BackupError.invalidFile
        }
        let defaults = UserDefaults.standard
        var restored = 0
        for (key, value) in stored
        where userDefaultsKeys.contains(key)
            || userDefaultsPrefixes.contains(where: { key.hasPrefix($0) }) {
            defaults.set(value, forKey: key)
            restored += 1
        }
        guard restored > 0 else { throw BackupError.invalidFile }
        return restored
    }
}
