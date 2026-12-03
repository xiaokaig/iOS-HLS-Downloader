import Foundation

/// 一个书库配置。OPDS 地址里通常带着 apiKey，等同账号密码，所以只能存在本机，
/// 不允许写死进代码或 iCloud。
struct OPDSCatalog: Identifiable, Codable, Hashable {
    var id: UUID = UUID()
    var name: String
    var url: String
    /// "book" 书库（epub）/ "comic" 漫画（图片流）
    var kind: String?
    /// Komga 这类书库的 OPDS 走 Basic Auth，Kavita 用地址里的 key，留空即可。
    var username: String?
    var password: String?

    var resolvedKind: String { kind ?? "book" }
}

@MainActor
final class OPDSCatalogStore: ObservableObject {
    static let shared = OPDSCatalogStore()

    @Published private(set) var catalogs: [OPDSCatalog] = []

    private let storageKey = "opds.catalogs"

    init() {
        load()
    }

    func catalogs(of kind: String) -> [OPDSCatalog] {
        catalogs.filter { $0.resolvedKind == kind }
    }

    func add(name: String, url: String, kind: String, username: String, password: String) {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if title.isEmpty {
            // 地址里带密钥，标题别把密钥露出来，只取域名。
            title = URL(string: trimmed)?.host ?? (kind == "comic" ? "漫画库" : "书库")
        }
        let user = username.trimmingCharacters(in: .whitespacesAndNewlines)
        var catalog = OPDSCatalog(name: title, url: trimmed, kind: kind)
        catalog.username = user.isEmpty ? nil : user
        catalog.password = password.isEmpty ? nil : password

        if let index = catalogs.firstIndex(where: { $0.url == trimmed }) {
            catalog.id = catalogs[index].id
            catalogs[index] = catalog
        } else {
            catalogs.append(catalog)
        }
        save()
    }

    func remove(_ catalog: OPDSCatalog) {
        catalogs.removeAll { $0.id == catalog.id }
        save()
    }

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode([OPDSCatalog].self, from: data) else { return }
        catalogs = decoded
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(catalogs) else { return }
        UserDefaults.standard.set(data, forKey: storageKey)
    }
}
