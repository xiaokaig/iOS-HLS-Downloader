import Foundation
import UIKit
import ZIPFoundation
import CryptoKit

/// 用户数据的备份与恢复：配置（UserDefaults 白名单）打成一个 plist，
/// 连同本地电子书目录一起压成 zip，交给 AList 模块上传。
enum BackupManager {
    static let formatVersion = 2
    /// AList 上的固定子目录，和视频分开存。
    static let folderName = "HLSBackup"

    /// 只备份“配置”，不备份各种缓存和临时 UI 状态。
    static let userDefaultsKeys: [String] = [
        "adBlockBuiltinEnabled", "adBlockFullRules", "adBlockResourceRulesEnabled", "adBlockSummary",
        "adRedirectBlockingEnabled", "adRulesAutoUpdate",
        "alistBaseURL", "alistChooseDirectoryOnUpload", "alistTargetDirectory", "alistTargetDirectoryByCategory", "alistUsername",
        "browserBookmarks.v1", "browserTabs.v1", "browserActiveTab.v1", "browserZoomLevel",
        "browserCustomHomeURL", "browserHomePage", "browserHomeShortcuts",
        "browserMenuDownloadOrder", "browserMenuRecordOrder", "defaultSearchEngine",
        "hlsDeleteSourceAfterDownload", "hlsDownloadStripMarkedAds", "hlsSniffingEnabled", "hlsStripMarkedAds",
        "hlsStreamCacheEnabled", "hlsStreamCacheLimitMB",
        "popupBlockingEnabled", "restoreTabsOnLaunch",
        "reader.comic.catalog", "reader.comic.recent", "reader.fontSize", "reader.lastBookID",
        "reader.tab", "reader.theme",
        "tvboxAggregateSearch", "tvboxCurrentSourceAddress", "tvboxHideEmptyCategories",
        "tvboxSourceHistory", "tvboxPlaybackHistory", "tvboxPinnedSiteAPIs", "playerAutoNextEpisode",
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

    struct Summary {
        let url: URL
        let configCount: Int
        let bookCount: Int
        let bytes: Int64
    }

    static func fileName(for date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return "hls-backup-\(formatter.string(from: date)).zip"
    }

    static var documentsDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    static var readerDirectory: URL {
        documentsDirectory.appendingPathComponent("reader", isDirectory: true)
    }

    private static func collectedDefaults() -> [String: Any] {
        let defaults = UserDefaults.standard
        var stored: [String: Any] = [:]
        for key in userDefaultsKeys {
            if let value = defaults.object(forKey: key) { stored[key] = value }
        }
        for (key, value) in defaults.dictionaryRepresentation()
        where userDefaultsPrefixes.contains(where: { key.hasPrefix($0) }) {
            stored[key] = value
        }
        return stored
    }

    private static func configData(from stored: [String: Any]) throws -> Data {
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
        return try PropertyListSerialization.data(fromPropertyList: payload, format: .binary, options: 0)
    }

    /// 配置内容的指纹，用来判断「这段配置和上次备份的是不是一样」。
    static func configFingerprint() -> String {
        let stored = collectedDefaults()
        guard let data = try? configData(from: stored) else { return "" }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// 生成备份包：config.plist + （可选）reader 目录（电子书、书库索引、封面）。
    static func makeBackupArchive(includeBooks: Bool = true, name: String? = nil) throws -> Summary {
        let stored = collectedDefaults()
        let config = try configData(from: stored)

        let staging = FileManager.default.temporaryDirectory
            .appendingPathComponent("HLSBackup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        try config.write(to: staging.appendingPathComponent("config.plist"), options: .atomic)

        let zipURL = FileManager.default.temporaryDirectory.appendingPathComponent(name ?? fileName())
        try? FileManager.default.removeItem(at: zipURL)
        let archive = try Archive(url: zipURL, accessMode: .create)
        try archive.addEntry(with: "config.plist", relativeTo: staging, compressionMethod: .deflate)

        var bookCount = 0
        let docs = documentsDirectory
        let reader = readerDirectory
        if includeBooks, FileManager.default.fileExists(atPath: reader.path) {
            let enumerator = FileManager.default.enumerator(at: reader, includingPropertiesForKeys: [.isDirectoryKey])
            while let fileURL = enumerator?.nextObject() as? URL {
                let isDirectory = (try? fileURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                if isDirectory { continue }
                let relative = "reader/" + fileURL.path.replacingOccurrences(of: reader.path + "/", with: "")
                // 电子书本身已经是压缩包，再 deflate 只是白烧 CPU。
                try archive.addEntry(with: relative, fileURL: fileURL, compressionMethod: .none)
                if relative.contains("/opds/books/") { bookCount += 1 }
            }
        }

        let bytes = (try? FileManager.default.attributesOfItem(atPath: zipURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        return Summary(url: zipURL, configCount: stored.count, bookCount: bookCount, bytes: bytes)
    }

    /// 解包恢复：配置写回 UserDefaults，reader 目录整体替换（失败回滚旧目录）。
    static func restore(archive data: Data) throws -> (config: Int, books: Int) {
        let staging = FileManager.default.temporaryDirectory
            .appendingPathComponent("HLSRestore-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }

        let zipURL = staging.appendingPathComponent("backup.zip")
        try data.write(to: zipURL, options: .atomic)
        let archive = try Archive(url: zipURL, accessMode: .read)
        let unzipped = staging.appendingPathComponent("unzipped", isDirectory: true)
        try FileManager.default.createDirectory(at: unzipped, withIntermediateDirectories: true)
        for entry in archive {
            guard !entry.path.contains("..") else { continue }
            let destination = unzipped.appendingPathComponent(entry.path)
            _ = try archive.extract(entry, to: destination)
        }

        let configURL = unzipped.appendingPathComponent("config.plist")
        guard let configData = try? Data(contentsOf: configURL) else { throw BackupError.invalidFile }
        let configCount = try restoreConfig(data: configData)

        var bookCount = 0
        let newReader = unzipped.appendingPathComponent("reader", isDirectory: true)
        if FileManager.default.fileExists(atPath: newReader.path) {
            let books = newReader.appendingPathComponent("opds/books", isDirectory: true)
            if let items = try? FileManager.default.contentsOfDirectory(atPath: books.path) {
                bookCount = items.count
            }
            let target = readerDirectory
            let rollback = documentsDirectory.appendingPathComponent("reader.old-\(Int(Date().timeIntervalSince1970))", isDirectory: true)
            let hadOld = FileManager.default.fileExists(atPath: target.path)
            if hadOld { try FileManager.default.moveItem(at: target, to: rollback) }
            do {
                try FileManager.default.moveItem(at: newReader, to: target)
                if hadOld { try? FileManager.default.removeItem(at: rollback) }
            } catch {
                if hadOld { try? FileManager.default.moveItem(at: rollback, to: target) }
                throw error
            }
        }
        return (configCount, bookCount)
    }

    private static func restoreConfig(data: Data) throws -> Int {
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
