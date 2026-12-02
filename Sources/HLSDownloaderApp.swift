import SwiftUI
import UIKit

/// 后台下载会话完成事件要靠 AppDelegate 接：系统在 App 已经不在运行时也会调到这里，
/// 必须把 completionHandler 交给会话中心，等它把文件落盘后再回调系统。
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        guard identifier == BackgroundDownloadCenter.sessionIdentifier else {
            completionHandler()
            return
        }
        AppDiagnostics.shared.log("APP", "后台会话事件唤醒 identifier=\(identifier)")
        BackgroundDownloadCenter.shared.handleEvents(completionHandler: completionHandler)
    }
}

@main
struct HLSDownloaderApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        AppDiagnostics.shared.log("APP", "应用进程启动")
        // 失败日志要带当时的网络类型，启动就把路径监控跑起来，别等出错才第一次采样。
        _ = NetworkStatusMonitor.shared
        // 提前把后台会话建出来，让它接回系统里还在跑的任务。
        _ = BackgroundDownloadCenter.shared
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
