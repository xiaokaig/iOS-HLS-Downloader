import SwiftUI

@main
struct HLSDownloaderApp: App {
    init() {
        AppDiagnostics.shared.log("APP", "应用进程启动")
        // 先把 WebKit / 内容进程拉起来，别把这一秒多留到用户第一次点页面的时候。
        WebKitPrewarm.startIfNeeded()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
