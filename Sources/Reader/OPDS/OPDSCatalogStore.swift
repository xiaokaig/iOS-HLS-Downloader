import Foundation

/// 一个书库配置。OPDS 地址里通常带着 apiKey，等同账号密码，所以只能存在本机，
/// 不允许写死进代码或 iCloud。
struct OPDSCatalog: Identifiable, Codable, Hashable {
    var id: UUID = UUID()
    var name: String
    var url: String
}

@MainActor
final class OPDSCatalogStore: ObservableObject {
    static let shared = OPDSCatalogStore()

    @Published private(set) var catalogs: [OPDSCatalog] = []

    private let storageKey = "opds.catalogs"

    init() {
        load()
    }

    func add(name: String, url: String) {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if title.isEmpty {
            // 地址里带密钥，标题别把密钥露出来，只取域名。
            title = URL(string: trimmed)?.host ?? "书库"
        }
        // 同一个地址不重复添加。
        if let index = catalogs.firstIndex(where: { $0.url == trimmed }) {
            catalogs[index].name = title
        } else {
            catalogs.append(OPDSCatalog(name: title, url: trimmed))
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
