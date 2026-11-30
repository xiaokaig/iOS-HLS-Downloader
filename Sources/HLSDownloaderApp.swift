import SwiftUI

@main
struct HLSDownloaderApp: App {
    init() {
        AppDiagnostics.shared.log("APP", "应用进程启动")
        // 失败日志要带当时的网络类型，启动就把路径监控跑起来，别等出错才第一次采样。
        _ = NetworkStatusMonitor.shared
        // 预热暂时停用：276 真机日志显示隐藏 WebView 和首个标签页抢内容进程，
        // 首次导航反而从 0.05 秒涨到 0.87 秒，而预热自己在 1.31 秒才就绪、没赶上首屏。
        // WebKitPrewarm.swift 原样保留，先验证关掉预热后的效果再决定复用还是删除。
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
