import Foundation
import SwiftUI
import WebKit

/// 一类可清除的浏览器数据。
struct BrowserDataCategory: Identifiable {
    let id: String
    let title: String
    let detail: String
    let icon: String
    let dataTypes: [String]
    let clearsURLCache: Bool
    let clearsHistory: Bool
    var bytes: Int = 0
    var recordCount: Int = 0
    var selected = true
}

struct BrowserDataDomain: Identifiable {
    let id: String
    let name: String
    /// WebKit 不公开单个站点的体积，这里只记录该站点包含的数据类别数量。
    let kinds: Int
}

@MainActor
final class BrowserDataModel: ObservableObject {
    @Published var categories: [BrowserDataCategory] = BrowserDataModel.makeCategories()
    @Published private(set) var isScanning = false
    @Published private(set) var isClearing = false
    @Published private(set) var siteCount = 0
    @Published private(set) var recordCount = 0
    @Published private(set) var urlCacheDiskBytes = 0
    @Published private(set) var urlCacheMemoryBytes = 0
    @Published private(set) var domains: [BrowserDataDomain] = []
    @Published private(set) var statusMessage: String?

    private var library: BrowserLibraryStore?
    private static let historyKey = "browsingHistory.v1"

    /// 由界面在出现时挂上共享的历史库（避免在 View 初始化里跨 actor 构造）。
    func load(library: BrowserLibraryStore) async {
        self.library = library
        await refresh()
    }

    static func makeCategories() -> [BrowserDataCategory] {
        [
            BrowserDataCategory(
                id: "cookies",
                title: "Cookie",
                detail: "登录状态与站点偏好",
                icon: "key.fill",
                dataTypes: [WKWebsiteDataTypeCookies],
                clearsURLCache: false,
                clearsHistory: false
            ),
            BrowserDataCategory(
                id: "storage",
                title: "网站存储",
                detail: "localStorage、IndexedDB、Service Worker",
                icon: "externaldrive.fill",
                dataTypes: [
                    WKWebsiteDataTypeLocalStorage,
                    WKWebsiteDataTypeSessionStorage,
                    WKWebsiteDataTypeIndexedDBDatabases,
                    WKWebsiteDataTypeWebSQLDatabases,
                    WKWebsiteDataTypeServiceWorkerRegistrations,
                    WKWebsiteDataTypeOfflineWebApplicationCache,
                ],
                clearsURLCache: false,
                clearsHistory: false
            ),
            BrowserDataCategory(
                id: "cache",
                title: "缓存文件",
                detail: "网页缓存（磁盘 + 内存 + URLCache）",
                icon: "shippingbox.fill",
                dataTypes: [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache],
                clearsURLCache: true,
                clearsHistory: false
            ),
            BrowserDataCategory(
                id: "history",
                title: "浏览历史",
                detail: "本机访问记录",
                icon: "clock.arrow.circlepath",
                dataTypes: [],
                clearsURLCache: false,
                clearsHistory: true
            ),
        ]
    }

    var totalBytes: Int { categories.reduce(0) { $0 + $1.bytes } }
    var selectedCategories: [BrowserDataCategory] { categories.filter(\.selected) }
    var selectedBytes: Int { selectedCategories.reduce(0) { $0 + $1.bytes } }

    /// 统计当前占用。WebKit 不公开每条网站数据的体积（`WKWebsiteDataRecord` 只有
    /// displayName / dataTypes），所以体积按 WebKit 数据目录的实际磁盘占用估算，
    /// 记录条数仍用公开 API 取，保证「类别、条数、总量」三者互相自洽。
    func refresh() async {
        isScanning = true
        defer { isScanning = false }

        let store = WKWebsiteDataStore.default()
        let allTypes = Set(categories.flatMap(\.dataTypes))
        let records: [WKWebsiteDataRecord]
        if allTypes.isEmpty {
            records = []
        } else {
            records = await store.dataRecords(ofTypes: allTypes)
        }

        var recordsByCategory: [String: Int] = [:]
        var domainKinds: [String: Set<String>] = [:]

        for record in records {
            let matched = categories.filter {
                !$0.dataTypes.isEmpty && !Set($0.dataTypes).isDisjoint(with: record.dataTypes)
            }
            guard !matched.isEmpty else { continue }
            domainKinds[record.displayName, default: []].formUnion(record.dataTypes)
            for category in matched {
                recordsByCategory[category.id, default: 0] += 1
            }
        }

        urlCacheDiskBytes = URLCache.shared.currentDiskUsage
        urlCacheMemoryBytes = URLCache.shared.currentMemoryUsage

        let disk = Self.measureWebKitData()
        let historyBytes = UserDefaults.standard.data(forKey: Self.historyKey)?.count ?? 0
        let historyCount = library?.browsingHistory.count ?? 0

        for index in categories.indices {
            let category = categories[index]
            switch category.id {
            case "cookies":
                categories[index].bytes = disk.cookies
                categories[index].recordCount = recordsByCategory[category.id] ?? 0
            case "storage":
                categories[index].bytes = disk.storage
                categories[index].recordCount = recordsByCategory[category.id] ?? 0
            case "cache":
                // 除 Cookie / 站点存储以外的 WebKit 目录都算缓存，再加上 URLCache。
                categories[index].bytes = disk.cache + urlCacheDiskBytes + urlCacheMemoryBytes
                categories[index].recordCount = recordsByCategory[category.id] ?? 0
            case "history":
                categories[index].bytes = historyBytes
                categories[index].recordCount = historyCount
            default:
                categories[index].bytes = 0
                categories[index].recordCount = recordsByCategory[category.id] ?? 0
            }
        }

        siteCount = domainKinds.count
        recordCount = records.count
        domains = domainKinds
            .map { BrowserDataDomain(id: $0.key, name: $0.key, kinds: $0.value.count) }
            .sorted { $0.kinds == $1.kinds ? $0.name < $1.name : $0.kinds > $1.kinds }
    }

    private struct DiskUsage {
        var cookies = 0
        var storage = 0
        var cache = 0
    }

    private static func measureWebKitData() -> DiskUsage {
        var usage = DiskUsage()
        guard let root = webKitWebsiteDataDirectory() else { return usage }
        let items = (try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: []
        )) ?? []
        var total = 0
        for item in items {
            let size = directorySize(item)
            total += size
            let name = item.lastPathComponent.lowercased()
            if name.contains("cookie") {
                usage.cookies += size
            } else if name.contains("localstorage") || name.contains("indexeddb")
                        || name.contains("serviceworker") || name.contains("websql")
                        || name.contains("database") || name.contains("sessionstorage")
                        || name.contains("applicationcache") {
                usage.storage += size
            }
        }
        usage.cache = max(0, total - usage.cookies - usage.storage)
        return usage
    }

    /// `Library/WebKit/<bundle id>/WebsiteData`：不同系统版本层级略有差异，按存在的那个取。
    private static func webKitWebsiteDataDirectory() -> URL? {
        let manager = FileManager.default
        let root = manager.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("WebKit", isDirectory: true)
        var candidates: [URL] = []
        if let subs = try? manager.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey]) {
            for sub in subs {
                candidates.append(sub.appendingPathComponent("WebsiteData", isDirectory: true))
            }
        }
        candidates.append(root.appendingPathComponent("WebsiteData", isDirectory: true))
        return candidates.first { manager.fileExists(atPath: $0.path) }
    }

    private static func directorySize(_ url: URL) -> Int {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey]
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: Array(keys),
            options: [],
            errorHandler: nil
        ) else { return 0 }
        var total = 0
        for case let file as URL in enumerator {
            guard let values = try? file.resourceValues(forKeys: keys), values.isRegularFile == true else { continue }
            total += values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0
        }
        return total
    }

    func clearSelected() async {
        let targets = selectedCategories
        guard !targets.isEmpty else { return }
        isClearing = true
        defer { isClearing = false }

        let store = WKWebsiteDataStore.default()
        let types = Set(targets.flatMap(\.dataTypes))
        if !types.isEmpty {
            await store.removeData(ofTypes: types, modifiedSince: .distantPast)
        }
        if targets.contains(where: \.clearsURLCache) {
            URLCache.shared.removeAllCachedResponses()
        }
        if targets.contains(where: { $0.id == "cookies" }) {
            // WKWebView 之外的 URLSession Cookie 也一起清掉。
            HTTPCookieStorage.shared.removeCookies(since: .distantPast)
        }
        if targets.contains(where: \.clearsHistory) {
            library?.clearBrowsingHistory()
        }

        let names = targets.map(\.title).joined(separator: "、")
        statusMessage = "已清除：\(names)"
        AppDiagnostics.shared.log("DATA", "清除浏览器数据：\(names)，类型 \(types.count) 项")
        await refresh()
    }
}

struct BrowserDataView: View {
    let library: BrowserLibraryStore
    @StateObject private var model = BrowserDataModel()
    @State private var showingConfirm = false

    var body: some View {
        List {
            Section {
                LabeledContent("合计占用", value: Self.bytesText(model.totalBytes))
                if model.isScanning {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("正在统计当前占用…").font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    LabeledContent("网站数据", value: "\(model.siteCount) 个站点 · \(model.recordCount) 条记录")
                    LabeledContent("URLCache", value: "\(Self.bytesText(model.urlCacheDiskBytes)) 磁盘 / \(Self.bytesText(model.urlCacheMemoryBytes)) 内存")
                }
            } header: {
                Text("当前占用")
            }

            Section {
                ForEach($model.categories) { $category in
                    Toggle(isOn: $category.selected) {
                        HStack(spacing: 12) {
                            Image(systemName: category.icon)
                                .font(.system(size: 15))
                                .foregroundStyle(.secondary)
                                .frame(width: 22)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(category.title)
                                Text(category.detail)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 8)
                            VStack(alignment: .trailing, spacing: 2) {
                                Text(Self.bytesText(category.bytes))
                                    .font(.footnote.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                if category.recordCount > 0 {
                                    Text("\(category.recordCount) 条")
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                }
                            }
                        }
                    }
                }
            } header: {
                Text("选择要清除的内容")
            } footer: {
                Text("清除 Cookie 后需重新登录；书签和下载记录不受影响。")
            }

            if !model.domains.isEmpty {
                Section {
                    NavigationLink {
                        BrowserDataDomainList(domains: model.domains)
                    } label: {
                        Label("查看站点明细", systemImage: "list.bullet.rectangle")
                    }
                }
            }

            Section {
                Button(role: .destructive) {
                    showingConfirm = true
                } label: {
                    HStack {
                        Spacer()
                        if model.isClearing {
                            ProgressView().padding(.trailing, 6)
                        }
                        Text(model.selectedCategories.isEmpty
                             ? "未选择任何内容"
                             : "清除所选（\(Self.bytesText(model.selectedBytes))）")
                        Spacer()
                    }
                }
                .disabled(model.selectedCategories.isEmpty || model.isClearing || model.isScanning)

                if let status = model.statusMessage {
                    Text(status).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("清除浏览器数据")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await model.refresh() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(model.isScanning || model.isClearing)
            }
        }
        .task {
            await model.load(library: library)
        }
        .confirmationDialog("确认清除所选数据？", isPresented: $showingConfirm, titleVisibility: .visible) {
            Button("清除", role: .destructive) {
                Task { await model.clearSelected() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text(model.selectedCategories.map(\.title).joined(separator: "、") + " 将被删除，无法恢复。")
        }
    }

    static func bytesText(_ bytes: Int) -> String {
        guard bytes > 0 else { return "0 KB" }
        return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}

private struct BrowserDataDomainList: View {
    let domains: [BrowserDataDomain]

    var body: some View {
        List {
            Section {
                ForEach(domains.prefix(200)) { domain in
                    HStack {
                        Text(domain.name)
                            .font(.subheadline)
                            .lineLimit(1)
                        Spacer()
                        Text("\(domain.kinds) 类数据")
                            .font(.footnote.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            } footer: {
                if domains.count > 200 {
                    Text("仅列出数据类别最多的 200 个站点，共 \(domains.count) 个。系统不公开单个站点的体积。")
                } else {
                    Text("系统不公开单个站点的体积，这里只列数据类别数。")
                }
            }
        }
        .navigationTitle("站点明细")
        .navigationBarTitleDisplayMode(.inline)
    }
}
