import Foundation
import Network

/// 失败日志里带上当时的网络类型，用来区分「手机网络断了」和「WebKit 卡住」。
@MainActor
final class NetworkStatusMonitor {
    static let shared = NetworkStatusMonitor()

    private let monitor = NWPathMonitor()
    private(set) var summary = "未知"

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let text: String
            if path.status != .satisfied {
                text = "无网络"
            } else if path.usesInterfaceType(.wifi) {
                text = path.isExpensive ? "WiFi(受限)" : "WiFi"
            } else if path.usesInterfaceType(.cellular) {
                text = path.isExpensive ? "蜂窝(受限)" : "蜂窝"
            } else if path.usesInterfaceType(.wiredEthernet) {
                text = "有线"
            } else {
                text = "其他"
            }
            Task { @MainActor in
                self?.summary = text
            }
        }
        monitor.start(queue: DispatchQueue(label: "app.network.status"))
    }
}
