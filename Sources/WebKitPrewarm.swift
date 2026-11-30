import Foundation
import WebKit

/// 启动即预热 WebKit。
///
/// 新建一个隐藏的 WKWebView 并加载空白页，把 WebKit 框架初始化、网络进程和内容进程
/// 提前拉起来。用户第一次点开页面时，"点下去 → 请求发出" 那一段空档（实测 1.0–1.5 秒）
/// 就不用再等一遍。预热本身不显示、不持有页面数据，只保留到进程结束。
@MainActor
enum WebKitPrewarm {
    private static var warmupView: WKWebView?
    private static var delegate: PrewarmDelegate?

    static func startIfNeeded() {
        guard warmupView == nil else { return }
        let started = Date()
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: configuration)
        view.isOpaque = false
        let navDelegate = PrewarmDelegate(started: started)
        view.navigationDelegate = navDelegate
        view.loadHTMLString(
            "<!doctype html><html><head><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\"></head><body></body></html>",
            baseURL: nil
        )
        warmupView = view
        delegate = navDelegate
        let seconds = String(format: "%.2f", Date().timeIntervalSince(started))
        AppDiagnostics.shared.log("WEBKIT", "预热已发起（创建 WebView 用时 \(seconds) 秒）")
    }
}

private final class PrewarmDelegate: NSObject, WKNavigationDelegate {
    private let started: Date

    init(started: Date) {
        self.started = started
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let seconds = String(format: "%.2f", Date().timeIntervalSince(started))
        AppDiagnostics.shared.log("WEBKIT", "预热完成（空白页就绪，总用时 \(seconds) 秒）")
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let seconds = String(format: "%.2f", Date().timeIntervalSince(started))
        AppDiagnostics.shared.log("WEBKIT", "预热失败（\(seconds) 秒）：\(error.localizedDescription)")
    }
}
