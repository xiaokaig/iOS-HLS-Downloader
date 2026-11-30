import SwiftUI
import WebKit

@MainActor
final class AppDiagnostics: ObservableObject {
    static let shared = AppDiagnostics()

    @Published private(set) var recentText = ""
    private let fileURL: URL
    private let maxBytes = 2 * 1024 * 1024
    private let previewBytes = 20_000
    private var lastPreviewUpdate = Date.distantPast
    private var lastEventAt: [String: Date] = [:]
    private var suppressedCounts: [String: Int] = [:]
    private static let formatter: ISO8601DateFormatter = {
        let value = ISO8601DateFormatter()
        value.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return value
    }()

    private init() {
        let manager = FileManager.default
        // 日志放 Application Support：以前写在 Documents 里，会被「已下载」当成本地文件列出来。
        let support = manager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Diagnostics", isDirectory: true)
        try? manager.createDirectory(at: support, withIntermediateDirectories: true)
        let target = support.appendingPathComponent("app-diagnostics.log")
        let legacy = manager.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("app-diagnostics.log")
        if manager.fileExists(atPath: legacy.path) {
            if manager.fileExists(atPath: target.path) {
                try? manager.removeItem(at: legacy)
            } else {
                try? manager.moveItem(at: legacy, to: target)
            }
        }
        fileURL = target
        if !manager.fileExists(atPath: fileURL.path) {
            manager.createFile(atPath: fileURL.path, contents: nil)
        }
        refresh()
        log("APP", "诊断日志启动")
    }

    func log(_ category: String, _ message: String, deduplicateFor interval: TimeInterval = 1.0) {
        let key = category + "|" + message
        let now = Date()
        if let previous = lastEventAt[key], now.timeIntervalSince(previous) < interval {
            suppressedCounts[key, default: 0] += 1
            return
        }

        let suppressed = suppressedCounts.removeValue(forKey: key) ?? 0
        lastEventAt[key] = now
        if lastEventAt.count > 500 {
            lastEventAt = lastEventAt.filter { now.timeIntervalSince($0.value) < 30 }
        }

        let suffix = suppressed > 0 ? "（相同事件合并 \(suppressed) 次）" : ""
        append("[\(Self.formatter.string(from: now))] [\(category)] \(message)\(suffix)\n")
    }

    private func append(_ line: String) {
        guard let data = line.data(using: .utf8) else { return }
        do {
            let handle = try FileHandle(forWritingTo: fileURL)
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
            try handle.close()

            let size = ((try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            if size > maxBytes {
                var contents = (try? Data(contentsOf: fileURL)) ?? Data()
                let keepFrom = contents.count / 2
                if let newline = contents[keepFrom...].firstIndex(of: 10) {
                    contents = Data(contents[(newline + 1)...])
                } else {
                    contents = Data()
                }
                try contents.write(to: fileURL, options: .atomic)
            }
        } catch {
            NSLog("Diagnostics write failed: %@", error.localizedDescription)
        }

        if Date().timeIntervalSince(lastPreviewUpdate) > 0.5 || line.contains("[ERROR]") {
            refresh()
        }
    }

    func refresh() {
        guard let data = try? Data(contentsOf: fileURL),
              let value = String(data: data, encoding: .utf8) else { return }
        recentText = String(value.suffix(previewBytes))
        lastPreviewUpdate = Date()
    }

    func copyRecent(maxLines: Int = 200) -> String {
        let value = (try? String(contentsOf: fileURL, encoding: .utf8)) ?? recentText
        return value.split(separator: "\n", omittingEmptySubsequences: false)
            .suffix(maxLines).joined(separator: "\n")
    }

    func exportURL() -> URL { fileURL }

    static func safeURL(_ url: URL?) -> String {
        guard var components = url.flatMap({ URLComponents(url: $0, resolvingAgainstBaseURL: false) }) else {
            return url?.absoluteString ?? "<nil>"
        }
        if components.user != nil { components.user = "[redacted]" }
        if components.password != nil { components.password = "[redacted]" }
        let sensitive = ["token", "access_token", "auth", "authorization", "key", "api_key", "password", "sign", "signature"]
        components.queryItems = components.queryItems?.map { item in
            sensitive.contains(item.name.lowercased())
                ? URLQueryItem(name: item.name, value: "[redacted]")
                : item
        }
        return components.string ?? "<invalid-url>"
    }
}

@MainActor
final class BrowserController: ObservableObject {
    @Published private(set) var canGoBack = false
    @Published private(set) var canGoForward = false
    @Published private(set) var isLoading = false
    @Published private(set) var estimatedProgress = 0.0
    @Published private(set) var showsNavigationProgress = false
    @Published private(set) var diagnostic = "等待输入网址"
    @Published private(set) var isShowingStartPage = true
    /// 新标签页的首次导航：第一帧就显示加载态，不先露起始页再突然换页。
    @Published private(set) var isColdStarting = false
    @Published private(set) var hasPresentedContent = false
    private var pendingColdURL: URL?
    @Published var webViewID = UUID()

    var webView: WKWebView?
    var retainedCoordinator: AnyObject?
    private var progressObservation: NSKeyValueObservation?
    private var requestedKey: String?
    private var navigationStartedAt: Date?

    func observeProgress(of view: WKWebView) {
        progressObservation?.invalidate()
        progressObservation = view.observe(\.estimatedProgress, options: [.initial, .new]) { [weak self] observed, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.estimatedProgress = observed.estimatedProgress
                if observed.isLoading { self.showsNavigationProgress = true }
            }
        }
    }

    private func finishProgress() {
        estimatedProgress = 1
        showsNavigationProgress = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self, self.estimatedProgress >= 1 else { return }
            self.showsNavigationProgress = false
            self.estimatedProgress = 0
        }
    }

    func load(_ url: URL) {
        guard let webView else {
            AppDiagnostics.shared.log("NAV", "WebView 尚未就绪，忽略导航请求")
            return
        }

        let key = Self.navigationKey(url)
        if isLoading, requestedKey == key {
            AppDiagnostics.shared.log("NAV", "忽略重复导航 url=\(AppDiagnostics.safeURL(url))")
            return
        }

        requestedKey = key
        isShowingStartPage = false
        navigationStartedAt = Date()
        estimatedProgress = 0.03
        showsNavigationProgress = true
        diagnostic = "阶段：正在加载\n地址：\(url.absoluteString)"
        AppDiagnostics.shared.log("NAV", "用户发起导航 url=\(AppDiagnostics.safeURL(url))")
        webView.load(URLRequest(url: url, cachePolicy: .useProtocolCachePolicy, timeoutInterval: 30))
        update(webView)
    }

    func goBack() {
        guard let webView, webView.canGoBack else { return }
        requestedKey = nil
        AppDiagnostics.shared.log("NAV", "用户后退")
        webView.goBack()
    }

    func goForward() {
        guard let webView, webView.canGoForward else { return }
        requestedKey = nil
        AppDiagnostics.shared.log("NAV", "用户前进")
        webView.goForward()
    }

    func reload() {
        guard let webView else { return }
        requestedKey = webView.url.map(Self.navigationKey)
        navigationStartedAt = Date()
        AppDiagnostics.shared.log("NAV", "用户刷新 url=\(AppDiagnostics.safeURL(webView.url))")
        webView.reload()
        update(webView)
    }

    func stopLoading() {
        guard let webView, webView.isLoading else { return }
        AppDiagnostics.shared.log("NAV", "用户停止加载")
        webView.stopLoading()
        isLoading = false
        finishProgress()
        update(webView)
    }

    private var pendingStartPage = false

    /// 新标签页从建出来的那一刻就进入"正在打开"状态：地址栏已经有目标，
    /// 页面区域显示加载占位，等内容开始呈现再平滑淡入。
    func beginColdNavigation(to url: URL) {
        pendingColdURL = url
        isShowingStartPage = false
        isColdStarting = true
        hasPresentedContent = false
        estimatedProgress = 0.03
        showsNavigationProgress = true
        diagnostic = "阶段：正在打开新标签页\n地址：\(url.absoluteString)"
        AppDiagnostics.shared.log("NAV", "新标签页冷启动 url=\(AppDiagnostics.safeURL(url))")
        // 复用的 WebView 已经存在时不必排队，直接起导航，避免占位层卡住。
        if webView != nil {
            pendingColdURL = nil
            load(url)
        }
    }

    /// 新 WebView 建好后取一次待加载地址，保证冷启动只发一次导航。
    func takePendingNavigation() -> URL? {
        defer { pendingColdURL = nil }
        return pendingColdURL
    }

    /// 页面开始呈现（didCommit）：关掉占位层，网页淡入。
    func markContentPresented() {
        guard !hasPresentedContent else { return }
        hasPresentedContent = true
        isColdStarting = false
    }

    func showStartPage() {
        isColdStarting = false
        hasPresentedContent = false
        isShowingStartPage = true
        guard let webView else {
            pendingStartPage = true
            webViewID = UUID()
            diagnostic = "阶段：正在恢复浏览器"
            AppDiagnostics.shared.log("NAV", "主页点击时 WebView 不在，触发重建并排队显示起始页")
            return
        }
        displayStartPage(in: webView)
    }

    func webViewDidAttach(_ view: WKWebView) {
        webView = view
        if pendingStartPage {
            pendingStartPage = false
            AppDiagnostics.shared.log("NAV", "WebView 已恢复，执行排队的主页请求")
            displayStartPage(in: view)
        }
    }

    private func displayStartPage(in view: WKWebView) {
        view.stopLoading()
        requestedKey = nil
        isShowingStartPage = true
        navigationStartedAt = Date()
        estimatedProgress = 0
        showsNavigationProgress = false
        diagnostic = "阶段：返回起始页"
        AppDiagnostics.shared.log("NAV", "返回应用起始页（显示原生起始页覆盖层）")
        // Keep a harmless blank document underneath. The visible start page is
        // the native SwiftUI overlay, not an empty HTML document.
        view.loadHTMLString("<!doctype html><html><head><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\"></head><body></body></html>", baseURL: nil)
        update(view)
    }

    func goHome() {
        guard let url = URL(string: "https://www.google.com/") else { return }
        load(url)
    }

    func rebuildWebView() {
        AppDiagnostics.shared.log("WEBKIT", "用户请求重建 WKWebView")
        webView?.stopLoading()
        progressObservation?.invalidate()
        progressObservation = nil
        webView?.navigationDelegate = nil
        webView?.uiDelegate = nil
        webView = nil
        retainedCoordinator = nil
        requestedKey = nil
        navigationStartedAt = nil
        canGoBack = false
        canGoForward = false
        isLoading = false
        diagnostic = "阶段：浏览器已重置"
        webViewID = UUID()
    }

    func dispose() {
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        webView?.uiDelegate = nil
        webView = nil
        retainedCoordinator = nil
    }

    static func navigationKey(_ url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url.absoluteString
        }
        components.fragment = nil
        if components.path.isEmpty { components.path = "/" }
        if (components.scheme == "https" && components.port == 443) ||
            (components.scheme == "http" && components.port == 80) {
            components.port = nil
        }
        return components.string ?? url.absoluteString
    }

    func recordStage(_ stage: String, view: WKWebView) {
        let address = view.url?.absoluteString ?? requestedKey ?? "未知"
        diagnostic = "阶段：\(stage)\n地址：\(address)\n加载状态：\(view.isLoading ? "加载中" : "已停止")"
        AppDiagnostics.shared.log("WEBKIT", "\(stage) url=\(AppDiagnostics.safeURL(view.url)) loading=\(view.isLoading)")
    }

    func recordError(_ error: Error, stage: String, view: WKWebView) {
        let value = error as NSError
        if value.domain == NSURLErrorDomain && value.code == NSURLErrorCancelled {
            AppDiagnostics.shared.log("NAV", "导航取消 -999（新导航替代或用户停止），不视为连接故障 url=\(AppDiagnostics.safeURL(view.url))")
            update(view)
            return
        }

        isColdStarting = false
        let elapsed = navigationStartedAt.map { String(format: "%.1f 秒", Date().timeIntervalSince($0)) } ?? "未知"
        let failedURL = value.userInfo[NSURLErrorFailingURLStringErrorKey] as? String
        diagnostic = "阶段：\(stage)\n耗时：\(elapsed)\n地址：\(view.url?.absoluteString ?? "未知")\n失败地址：\(failedURL ?? "未提供")\n错误域：\(value.domain)\n错误码：\(value.code)\n描述：\(value.localizedDescription)"
        requestedKey = nil
        finishProgress()
        AppDiagnostics.shared.log("ERROR", "stage=\(stage) elapsed=\(elapsed) domain=\(value.domain) code=\(value.code) description=\(value.localizedDescription) url=\(AppDiagnostics.safeURL(view.url))")
        update(view)
    }

    func navigationFinished(_ view: WKWebView) {
        requestedKey = nil
        diagnostic = "阶段：加载完成\n地址：\(view.url?.absoluteString ?? "未知")"
        finishProgress()
        update(view)
    }

    func update(_ view: WKWebView) {
        canGoBack = view.canGoBack
        canGoForward = view.canGoForward
        isLoading = view.isLoading
    }
}

struct BrowserView: UIViewRepresentable {
    let address: String
    @ObservedObject var controller: BrowserController
    let onCapture: (URL, [HTTPCookie], Bool) -> Void
    let onAddressChange: (String) -> Void
    let onNewTab: (URL?) -> Void
    let isSniffingEnabled: Bool
    let isVideoSniffingEnabled: Bool
    let isAdRedirectBlockingEnabled: Bool
    let isPopupBlockingEnabled: Bool
    let adRulesText: String
    let usesBuiltInAdRules: Bool
    /// 完整规则模式：不做域名/元素规则数量裁剪，代价是首次编译更慢。
    let usesFullAdRules: Bool
    let isDesktopMode: Bool
    let stripMobilePrefix: Bool
    let zoomLevel: Double

    private static let dplayerLayoutScript = """
    (() => {
      if (window.__appDPlayerLayoutInstalled) return;
      window.__appDPlayerLayoutInstalled = true;
      const styleId = '__app_dplayer_bottom_layout';
      const install = () => {
        if (!document.documentElement || document.getElementById(styleId)) return;
        const style = document.createElement('style');
        style.id = styleId;
        style.textContent = `
          .dplayer-controller {
            left: 0 !important; right: 0 !important; bottom: 0 !important;
            width: 100% !important; height: auto !important;
            box-sizing: border-box !important; padding: 0 18px 12px !important;
            display: flex !important; flex-direction: column !important;
            justify-content: flex-end !important;
          }
          .dplayer-controller .dplayer-bar-wrap {
            order: 1 !important; position: relative !important;
            left: auto !important; right: auto !important; bottom: auto !important;
            width: 100% !important; margin: 0 0 10px !important;
          }
          .dplayer-controller .dplayer-icons {
            order: 2 !important; display: flex !important;
            align-items: center !important; justify-content: space-between !important;
            width: 100% !important; height: 44px !important;
          }
          .dplayer-controller .dplayer-icons-left,
          .dplayer-controller .dplayer-icons-right {
            display: flex !important; align-items: center !important;
            gap: 16px !important; float: none !important;
          }
        `;
        document.documentElement.appendChild(style);
      };
      install();
      try {
        new MutationObserver(install).observe(document.documentElement || document, {
          childList: true, subtree: true
        });
      } catch (_) {}
    })();
    """;

    private static let nativeMediaScript = """
    (() => {
      if (window.__nativePageMediaReady) return;
      window.__nativePageMediaReady = true;
      const prepare = () => document.querySelectorAll('video').forEach(video => {
        video.setAttribute('playsinline', '');
        video.setAttribute('webkit-playsinline', '');
        video.playsInline = true;
      });
      prepare();
      try {
        new MutationObserver(prepare).observe(document.documentElement || document, {
          childList: true, subtree: true
        });
      } catch (_) {}
    })();
    """

    private static let newTabScript = """
    (() => {
      if (window.__appWindowOpenPatched) return;
      window.__appWindowOpenPatched = true;
      const post = value => {
        try {
          const target = new URL(String(value), location.href);
          if (!/^https?:$/.test(target.protocol)) return;
          window.webkit.messageHandlers.newTab.postMessage(target.href);
        } catch (_) {}
      };
      window.open = function(url) {
        let current = "";
        const locationProxy = {};
        Object.defineProperty(locationProxy, "href", {
          get() { return current || "about:blank"; },
          set(value) { current = String(value); if (current !== "about:blank") post(current); }
        });
        locationProxy.assign = value => { current = String(value); post(current); };
        locationProxy.replace = value => { current = String(value); post(current); };
        const child = {
          closed: false,
          focus() {},
          blur() {},
          close() { this.closed = true; }
        };
        Object.defineProperty(child, "location", {
          get() { return locationProxy; },
          set(value) { current = String(value); if (current !== "about:blank") post(current); }
        });
        if (url && String(url) !== "about:blank") {
          current = String(url);
          post(current);
        }
        return child;
      };
    })();
    """;

    private static let sniffingScript = """
    (() => {
      if (window.__hlsSnifferInstalled) return;
      window.__hlsSnifferInstalled = true;
      const seen = new Set();
      const notify = value => {
        try {
          const raw = value && value.url ? value.url : value;
          const absolute = new URL(String(raw), location.href).href;
          if (!/\\.m3u8(?:[/?#]|$)/i.test(absolute) || seen.has(absolute)) return;
          seen.add(absolute);
          if (seen.size > 300) seen.clear();
          window.webkit.messageHandlers.hls.postMessage(absolute);
        } catch (_) {}
      };
      const originalFetch = window.fetch;
      window.fetch = function(input, init) {
        const requestURL = input && input.url ? input.url : input;
        notify(requestURL);
        const promise = originalFetch.apply(this, arguments);
        promise.then(response => {
          const type = (response.headers.get('content-type') || '').toLowerCase();
          if (/mpegurl|vnd\\.apple\\.mpegurl/.test(type)) notify(response.url);
          else if (response.url && /\\.m3u8(?:[/?#]|$)/i.test(response.url)) notify(response.url);
          else response.clone().text().then(body => {
            if (body.trimStart().replace(/^\\uFEFF/, '').startsWith('#EXTM3U')) notify(response.url);
          }).catch(() => {});
        }).catch(() => {});
        return promise;
      };
      const originalOpen = XMLHttpRequest.prototype.open;
      XMLHttpRequest.prototype.open = function(method, url) {
        this.__hlsURL = url;
        notify(url);
        return originalOpen.apply(this, arguments);
      };
      const originalSend = XMLHttpRequest.prototype.send;
      XMLHttpRequest.prototype.send = function() {
        this.addEventListener('load', function() {
          try {
            const type = (this.getResponseHeader('content-type') || '').toLowerCase();
            const body = typeof this.responseText === 'string' ? this.responseText : '';
            if (/mpegurl|vnd\\.apple\\.mpegurl/.test(type) ||
                body.trimStart().replace(/^\\uFEFF/, '').startsWith('#EXTM3U')) {
              notify(this.responseURL || this.__hlsURL);
            }
          } catch (_) {}
        });
        return originalSend.apply(this, arguments);
      };
      try {
        const mediaSrc = Object.getOwnPropertyDescriptor(HTMLMediaElement.prototype, 'src');
        if (mediaSrc && mediaSrc.set && mediaSrc.get) {
          Object.defineProperty(HTMLMediaElement.prototype, 'src', {
            configurable: true,
            enumerable: mediaSrc.enumerable,
            get: mediaSrc.get,
            set(value) { notify(value); return mediaSrc.set.call(this, value); }
          });
        }
      } catch (_) {}
      const scan = () => {
        performance.getEntriesByType('resource').forEach(entry => {
          if (/\\.m3u8(?:[/?#]|$)/i.test(entry.name)) notify(entry.name);
        });
        document.querySelectorAll('video,source').forEach(node => {
          if (node.currentSrc) notify(node.currentSrc);
          if (node.src) notify(node.src);
        });
      };
      try {
        new PerformanceObserver(list => list.getEntries().forEach(entry => {
          if (/\\.m3u8(?:[/?#]|$)/i.test(entry.name)) notify(entry.name);
        })).observe({entryTypes:['resource']});
      } catch (_) {}
      try {
        new MutationObserver(scan).observe(document.documentElement,
          {childList:true,subtree:true,attributes:true,attributeFilter:['src']});
      } catch (_) {}
      scan();
    })();
    """

    private static let videoSniffingScript = #"""
    (() => {
      if (window.__videoSnifferInstalled) return;
      window.__videoSnifferInstalled = true;
      const seen = new Set();
      const extensions = /\.(?:mp4|m4v|mov|webm|mkv|avi)(?:[?#]|$)/i;
      const notify = (value, mime = "") => {
        try {
          const raw = value && value.url ? value.url : value;
          const url = new URL(String(raw), location.href);
          if (!/^https?:$/.test(url.protocol) || (!extensions.test(url.href) && !/^(?:video\/(?:mp4|quicktime|webm|x-m4v|x-msvideo|x-matroska))$/i.test(mime))) return;
          if (/\.(?:ts|m4s)(?:[?#]|$)/i.test(url.href)) return;
          if (seen.has(url.href)) return;
          seen.add(url.href);
          if (seen.size > 300) seen.clear();
          window.webkit.messageHandlers.video.postMessage(url.href);
        } catch (_) {}
      };
      const originalFetch = window.fetch;
      window.fetch = function(input, init) {
        const promise = originalFetch.apply(this, arguments);
        promise.then(response => notify(response.url || (input && input.url ? input.url : input),
          response.headers.get('content-type') || '')).catch(() => {});
        return promise;
      };
      const originalOpen = XMLHttpRequest.prototype.open;
      XMLHttpRequest.prototype.open = function(method, url) {
        this.__videoURL = url;
        notify(url);
        return originalOpen.apply(this, arguments);
      };
      const originalSend = XMLHttpRequest.prototype.send;
      XMLHttpRequest.prototype.send = function() {
        this.addEventListener('load', function() {
          try { notify(this.responseURL || this.__videoURL, this.getResponseHeader('content-type') || ''); }
          catch (_) {}
        });
        return originalSend.apply(this, arguments);
      };
      try {
        const mediaSrc = Object.getOwnPropertyDescriptor(HTMLMediaElement.prototype, 'src');
        if (mediaSrc && mediaSrc.set && mediaSrc.get) {
          Object.defineProperty(HTMLMediaElement.prototype, 'src', {
            configurable: true,
            enumerable: mediaSrc.enumerable,
            get: mediaSrc.get,
            set(value) { notify(value); return mediaSrc.set.call(this, value); }
          });
        }
      } catch (_) {}
      const scan = () => {
        performance.getEntriesByType('resource').forEach(entry => notify(entry.name));
        document.querySelectorAll('video,source').forEach(node => {
          if (node.currentSrc) notify(node.currentSrc);
          if (node.src) notify(node.src);
        });
      };
      try {
        new PerformanceObserver(list => list.getEntries().forEach(entry => notify(entry.name)))
          .observe({entryTypes:['resource']});
      } catch (_) {}
      try {
        new MutationObserver(scan).observe(document.documentElement,
          {childList:true,subtree:true,attributes:true,attributeFilter:['src']});
      } catch (_) {}
      scan();
    })();
    """#

    private func installCosmeticRules(in contentController: WKUserContentController, coordinator: Coordinator) {
        guard isAdRedirectBlockingEnabled else { return }
        let signature = "\(usesFullAdRules)-\(adRulesText.count)-\(adRulesText.hashValue)"
        if coordinator.cosmeticSignature != signature {
            coordinator.cosmeticSignature = signature
            coordinator.cosmeticScript = Self.cosmeticScript(from: adRulesText, limit: usesFullAdRules ? 20_000 : 3_000)
        }
        guard let source = coordinator.cosmeticScript else { return }
        contentController.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false))
    }

    private static func cosmeticScript(from adRulesText: String, limit: Int) -> String? {
        let entries: [[String: Any]] = adRulesText.components(separatedBy: .newlines).compactMap { raw in
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let marker = line.range(of: "##"), !line.contains("#@#") else { return nil }
            let hosts = String(line[..<marker.lowerBound]).split(separator: ",").map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            let selector = String(line[marker.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !hosts.isEmpty, !selector.isEmpty, selector.count <= 500 else { return nil }
            return ["hosts": hosts, "selector": selector]
        }
        .prefix(limit)
        .map { $0 }
        guard !entries.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: entries),
              let json = String(data: data, encoding: .utf8) else { return nil }
        return """
        (() => {
          const rules = \(json);
          const host = location.hostname.toLowerCase();
          const selectors = rules.filter(rule => rule.hosts.some(domain => host === domain || host.endsWith('.' + domain)))
            .map(rule => rule.selector);
          if (!selectors.length || document.getElementById('__app_ad_cosmetic_rules')) return;
          const style = document.createElement('style');
          style.id = '__app_ad_cosmetic_rules';
          style.textContent = selectors.map(selector => selector + '{display:none!important;visibility:hidden!important}').join('\\n');
          (document.head || document.documentElement).appendChild(style);
        })();
        """
    }

    private func installContentRules(in contentController: WKUserContentController, coordinator: Coordinator) {
        guard isAdRedirectBlockingEnabled else {
            contentController.removeAllContentRuleLists()
            coordinator.adRulesSignature = nil
            return
        }
        // 订阅规则可能有几万行，签名只算长度和哈希，避免每次更新都拼一遍巨大字符串。
        let signature = "\(usesBuiltInAdRules)-\(usesFullAdRules)-\(adRulesText.count)-\(adRulesText.hashValue)"
        guard coordinator.adRulesSignature != signature else { return }
        coordinator.adRulesSignature = signature
        guard let store = WKContentRuleListStore.default() else {
            AppDiagnostics.shared.log("ERROR", "WebKit 内容规则存储不可用")
            return
        }
        let compileStartedAt = Date()
        let domainList = Array(coordinator.ruleDomains()).sorted()
        guard !domainList.isEmpty else {
            contentController.removeAllContentRuleLists()
            return
        }

        // WebKit rejects an entire content-rule list when even one expression is
        // unsupported. Compile as a whole first, then bisect failed batches so a
        // malformed custom domain cannot disable every valid ad rule.
        func compile(_ subset: [String], completion: @escaping ([WKContentRuleList]) -> Void) {
            guard coordinator.adRulesSignature == signature else {
                completion([])
                return
            }
            guard !subset.isEmpty else {
                completion([])
                return
            }
            let rules: [[String: Any]] = subset.map { domain in
                return [
                    "trigger": ["url-filter": ".*", "if-domain": [domain, "*." + domain]],
                    "action": ["type": "block"]
                ]
            }
            guard let data = try? JSONSerialization.data(withJSONObject: rules),
                  let encoded = String(data: data, encoding: .utf8) else {
                completion([])
                return
            }
            // 标识符按规则内容做稳定哈希：WebKit 会缓存编译结果，
            // 加 UUID 会让每次启动都重编几万条规则。
            let identifier = "BrowserAdRules-\(Coordinator.stableHash(subset.joined(separator: ",")))"
            store.compileContentRuleList(
                forIdentifier: identifier,
                encodedContentRuleList: encoded
            ) { list, error in
                DispatchQueue.main.async {
                    guard coordinator.adRulesSignature == signature else {
                        completion([])
                        return
                    }
                    if let list {
                        completion([list])
                        return
                    }
                    if subset.count == 1 {
                        let detail = error as NSError?
                        AppDiagnostics.shared.log("ERROR", "跳过无法编译的广告域名：\(subset[0]) error=\(detail?.localizedDescription ?? "未知错误")")
                        completion([])
                        return
                    }
                    let middle = subset.count / 2
                    compile(Array(subset[..<middle])) { left in
                        compile(Array(subset[middle...])) { right in
                            completion(left + right)
                        }
                    }
                }
            }
        }

        let batches = stride(from: 0, to: domainList.count, by: 1000).map {
            Array(domainList[$0..<min($0 + 1000, domainList.count)])
        }
        func compileBatch(_ index: Int, accumulated: [WKContentRuleList]) {
            guard coordinator.adRulesSignature == signature else { return }
            guard index < batches.count else {
                contentController.removeAllContentRuleLists()
                accumulated.forEach { contentController.add($0) }
                if !accumulated.isEmpty {
                    coordinator.webView?.reload()
                    let seconds = String(format: "%.1f", Date().timeIntervalSince(compileStartedAt))
                    AppDiagnostics.shared.log("ADBLOCK", "网页资源规则已加载：\(domainList.count) 个域名，规则组 \(accumulated.count) 组，耗时 \(seconds) 秒")
                } else {
                    AppDiagnostics.shared.log("ERROR", "广告规则未能编译，未加载任何规则")
                }
                return
            }
            compile(batches[index]) { lists in
                compileBatch(index + 1, accumulated: accumulated + lists)
            }
        }
        compileBatch(0, accumulated: [])
    }

    func makeCoordinator() -> Coordinator {
        if let existing = controller.retainedCoordinator as? Coordinator {
            existing.onCapture = onCapture
            existing.onAddressChange = onAddressChange
            existing.onNewTab = onNewTab
            return existing
        }
        let coordinator = Coordinator(
            controller: controller,
            onCapture: onCapture,
            onAddressChange: onAddressChange,
            onNewTab: onNewTab,
            isSniffingEnabled: isSniffingEnabled,
            isVideoSniffingEnabled: isVideoSniffingEnabled,
            isAdRedirectBlockingEnabled: isAdRedirectBlockingEnabled,
            isPopupBlockingEnabled: isPopupBlockingEnabled,
            adRulesText: adRulesText,
            usesBuiltInAdRules: usesBuiltInAdRules,
            usesFullAdRules: usesFullAdRules
        )
        controller.retainedCoordinator = coordinator
        return coordinator
    }

    func makeUIView(context: Context) -> WKWebView {
        if let existing = controller.webView {
            let settingsChanged =
                context.coordinator.isDesktopMode != isDesktopMode ||
                context.coordinator.stripMobilePrefix != stripMobilePrefix ||
                context.coordinator.isSniffingEnabled != isSniffingEnabled ||
                context.coordinator.isVideoSniffingEnabled != isVideoSniffingEnabled ||
                context.coordinator.isAdRedirectBlockingEnabled != isAdRedirectBlockingEnabled ||
                context.coordinator.adRulesText != adRulesText ||
                context.coordinator.usesBuiltInAdRules != usesBuiltInAdRules ||
                context.coordinator.usesFullAdRules != usesFullAdRules
            existing.navigationDelegate = context.coordinator
            existing.uiDelegate = context.coordinator
            controller.observeProgress(of: existing)
            existing.customUserAgent = isDesktopMode
                ? "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"
                : nil
            context.coordinator.isDesktopMode = isDesktopMode
            context.coordinator.stripMobilePrefix = stripMobilePrefix
            context.coordinator.zoomLevel = zoomLevel
            existing.evaluateJavaScript("document.documentElement.style.zoom = '\(zoomLevel)'", completionHandler: nil)
            context.coordinator.isSniffingEnabled = isSniffingEnabled
            context.coordinator.isVideoSniffingEnabled = isVideoSniffingEnabled
            context.coordinator.isAdRedirectBlockingEnabled = isAdRedirectBlockingEnabled
            context.coordinator.isPopupBlockingEnabled = isPopupBlockingEnabled
            context.coordinator.adRulesText = adRulesText
            context.coordinator.usesBuiltInAdRules = usesBuiltInAdRules
            context.coordinator.usesFullAdRules = usesFullAdRules
            let contentController = existing.configuration.userContentController
            contentController.removeAllUserScripts()
            contentController.addUserScript(WKUserScript(source: Self.nativeMediaScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
            contentController.addUserScript(WKUserScript(source: Self.newTabScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
            contentController.addUserScript(WKUserScript(source: Self.dplayerLayoutScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
            if isSniffingEnabled {
                contentController.addUserScript(WKUserScript(source: Self.sniffingScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
            }
            if isVideoSniffingEnabled {
                contentController.addUserScript(WKUserScript(source: Self.videoSniffingScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
            }
            installCosmeticRules(in: contentController, coordinator: context.coordinator)
            installContentRules(in: contentController, coordinator: context.coordinator)
            context.coordinator.webView = existing
            if settingsChanged, existing.url != nil { existing.reload() }
            return existing
        }
        let contentController = WKUserContentController()
        contentController.addUserScript(WKUserScript(source: Self.nativeMediaScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        contentController.addUserScript(WKUserScript(source: Self.newTabScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        contentController.addUserScript(WKUserScript(source: Self.dplayerLayoutScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        if isSniffingEnabled {
            contentController.addUserScript(
                WKUserScript(source: Self.sniffingScript, injectionTime: .atDocumentStart, forMainFrameOnly: false)
            )
        }
        if isVideoSniffingEnabled {
            contentController.addUserScript(WKUserScript(source: Self.videoSniffingScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        }
        installCosmeticRules(in: contentController, coordinator: context.coordinator)
        contentController.add(WeakScriptMessageHandler(context.coordinator), name: "hls")
        contentController.add(WeakScriptMessageHandler(context.coordinator), name: "video")
        contentController.add(WeakScriptMessageHandler(context.coordinator), name: "newTab")
        installContentRules(in: contentController, coordinator: context.coordinator)

        let configuration = WKWebViewConfiguration()
        configuration.userContentController = contentController
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        // Keep media inside the page: website controls and player remain in charge.
        configuration.allowsInlineMediaPlayback = true
        configuration.allowsAirPlayForMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = .all

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        if isDesktopMode { webView.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15" }
        context.coordinator.isDesktopMode = isDesktopMode
        context.coordinator.stripMobilePrefix = stripMobilePrefix
        context.coordinator.zoomLevel = zoomLevel
        webView.uiDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        webView.allowsLinkPreview = true
        let refreshControl = UIRefreshControl()
        refreshControl.addTarget(context.coordinator, action: #selector(Coordinator.refreshPage), for: .valueChanged)
        webView.scrollView.refreshControl = refreshControl

        context.coordinator.webView = webView
        controller.webViewDidAttach(webView)
        controller.observeProgress(of: webView)

        // Initial navigation occurs once: 优先用新标签排队的目标地址，
        // 否则回落到标签保存的地址（后台标签切回来时恢复页面）。
        if let pending = controller.takePendingNavigation() {
            controller.load(pending)
        } else if let url = URL(string: address), let scheme = url.scheme, ["http", "https"].contains(scheme), url.host != nil {
            controller.load(url)
        }
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.onCapture = onCapture
        context.coordinator.onAddressChange = onAddressChange
        context.coordinator.onNewTab = onNewTab
        let adBlockToggled = context.coordinator.isAdRedirectBlockingEnabled != isAdRedirectBlockingEnabled
        context.coordinator.isAdRedirectBlockingEnabled = isAdRedirectBlockingEnabled
        context.coordinator.isPopupBlockingEnabled = isPopupBlockingEnabled
        let cosmeticRulesChanged = context.coordinator.adRulesText != adRulesText
            || context.coordinator.usesBuiltInAdRules != usesBuiltInAdRules
            || context.coordinator.usesFullAdRules != usesFullAdRules
        context.coordinator.adRulesText = adRulesText
        context.coordinator.usesBuiltInAdRules = usesBuiltInAdRules
        context.coordinator.usesFullAdRules = usesFullAdRules
        installContentRules(in: webView.configuration.userContentController, coordinator: context.coordinator)
        let desktopModeChanged = context.coordinator.isDesktopMode != isDesktopMode
        let stripPrefixChanged = context.coordinator.stripMobilePrefix != stripMobilePrefix
        if desktopModeChanged || stripPrefixChanged {
            context.coordinator.isDesktopMode = isDesktopMode
            context.coordinator.stripMobilePrefix = stripMobilePrefix
            webView.customUserAgent = isDesktopMode ? "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15" : nil
            if webView.url != nil { webView.reload() }
        }
        if context.coordinator.zoomLevel != zoomLevel {
            context.coordinator.zoomLevel = zoomLevel
            webView.evaluateJavaScript("document.documentElement.style.zoom = '\(zoomLevel)'", completionHandler: nil)
        }
        if controller.webView !== webView {
            controller.webViewDidAttach(webView)
            context.coordinator.webView = webView
        }

        // The address field is presentation state, never a navigation command.
        // All user navigation is routed explicitly through BrowserController.
        let sniffingChanged = context.coordinator.isSniffingEnabled != isSniffingEnabled
        let videoSniffingChanged = context.coordinator.isVideoSniffingEnabled != isVideoSniffingEnabled
        if sniffingChanged || videoSniffingChanged || cosmeticRulesChanged {
            context.coordinator.isSniffingEnabled = isSniffingEnabled
            context.coordinator.isVideoSniffingEnabled = isVideoSniffingEnabled
            let contentController = webView.configuration.userContentController
            contentController.removeAllUserScripts()
            contentController.addUserScript(WKUserScript(source: Self.nativeMediaScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
            contentController.addUserScript(WKUserScript(source: Self.newTabScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
            if isSniffingEnabled {
                contentController.addUserScript(WKUserScript(source: Self.sniffingScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
            }
            if isVideoSniffingEnabled {
                contentController.addUserScript(WKUserScript(source: Self.videoSniffingScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
            }
            installCosmeticRules(in: contentController, coordinator: context.coordinator)
            AppDiagnostics.shared.log("SNIFF", "脚本更新 HLS=\(isSniffingEnabled) 普通视频=\(isVideoSniffingEnabled) 元素规则变化=\(cosmeticRulesChanged)")
            if webView.url != nil { webView.reload() }
        }
        // 关掉广告拦截后，已经注入的元素隐藏脚本要随页面一起清掉。
        if adBlockToggled, !isAdRedirectBlockingEnabled, webView.url != nil {
            webView.reload()
        }
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        // Keep inactive tab WebViews and their navigation state alive.
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
        let controller: BrowserController
        weak var webView: WKWebView?
        var onCapture: (URL, [HTTPCookie], Bool) -> Void
        var onAddressChange: (String) -> Void
        var onNewTab: (URL?) -> Void
        var isSniffingEnabled: Bool
        var isVideoSniffingEnabled: Bool
        var isAdRedirectBlockingEnabled: Bool
        var isPopupBlockingEnabled: Bool
        var adRulesText: String
        var usesBuiltInAdRules: Bool
        var usesFullAdRules: Bool
        var isDesktopMode = false
        var stripMobilePrefix = false
        var zoomLevel = 1.0
        var adRulesSignature: String?
        var cosmeticSignature: String?
        var cosmeticScript: String?
        private var cachedRuleSignature: String?
        private var cachedRuleDomainsSet: Set<String> = []

        /// 规则文本可能上百万字符，解析只在文本变化时做一次。
        func ruleDomains() -> Set<String> {
            let signature = "\(usesBuiltInAdRules)-\(usesFullAdRules)-\(adRulesText.count)-\(adRulesText.hashValue)"
            if cachedRuleSignature != signature {
                cachedRuleSignature = signature
                cachedRuleDomainsSet = Self.parseRuleDomains(
                    adRulesText,
                    includeBuiltIn: usesBuiltInAdRules,
                    maxDomains: usesFullAdRules ? 200_000 : 12_000
                )
            }
            return cachedRuleDomainsSet
        }

        static func stableHash(_ text: String) -> String {
            var hash: UInt64 = 0xcbf29ce484222325
            for byte in text.utf8 {
                hash ^= UInt64(byte)
                hash = hash &* 0x100000001b3
            }
            return String(hash, radix: 16)
        }

        static func parseRuleDomains(_ text: String, includeBuiltIn: Bool, maxDomains: Int) -> Set<String> {
            var domains = includeBuiltIn ? Self.builtInAdDomains : []
            for raw in text.components(separatedBy: .newlines) {
                if domains.count >= maxDomains { break }
                let line = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if line.isEmpty || line.hasPrefix("!") || line.hasPrefix("[") || line.hasPrefix("@@") { continue }
                if line.contains("##") { continue }
                var candidate = line
                if candidate.hasPrefix("||") {
                    candidate = String(candidate.dropFirst(2))
                    candidate = String(candidate.prefix { $0 != "^" && $0 != "/" && $0 != "$" && $0 != "*" && $0 != "|" })
                } else if candidate.contains("/") || candidate.contains(":") || candidate.contains(" ") {
                    continue
                }
                guard candidate.contains("."), candidate.utf8.count <= 253 else { continue }
                let labels = candidate.split(separator: ".", omittingEmptySubsequences: false)
                guard labels.count >= 2, labels.allSatisfy({ label in
                    label.utf8.count <= 63 &&
                    label.range(of: #"^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?$"#, options: .regularExpression) != nil
                }) else { continue }
                domains.insert(candidate)
            }
            return domains
        }

        private static let builtInAdDomains: Set<String> = [
            "doubleclick.net",
            "googlesyndication.com",
            "googleadservices.com",
            "adservice.google.com",
            "popads.net",
            "popcash.net",
            "propellerads.com",
            "taboola.com",
            "outbrain.com",
            "adnxs.com",
            "exoclick.com",
            "trafficjunky.net",
            "adsterra.com"
        ]

        init(
            controller: BrowserController,
            onCapture: @escaping (URL, [HTTPCookie], Bool) -> Void,
            onAddressChange: @escaping (String) -> Void,
            onNewTab: @escaping (URL?) -> Void,
            isSniffingEnabled: Bool,
            isVideoSniffingEnabled: Bool,
            isAdRedirectBlockingEnabled: Bool,
            isPopupBlockingEnabled: Bool,
            adRulesText: String,
            usesBuiltInAdRules: Bool,
            usesFullAdRules: Bool
        ) {
            self.controller = controller
            self.onCapture = onCapture
            self.onAddressChange = onAddressChange
            self.onNewTab = onNewTab
            self.isSniffingEnabled = isSniffingEnabled
            self.isVideoSniffingEnabled = isVideoSniffingEnabled
            self.isAdRedirectBlockingEnabled = isAdRedirectBlockingEnabled
            self.isPopupBlockingEnabled = isPopupBlockingEnabled
            self.adRulesText = adRulesText
            self.usesBuiltInAdRules = usesBuiltInAdRules
            self.usesFullAdRules = usesFullAdRules
        }

        private func isBlockedAdDomain(_ host: String) -> Bool {
            let normalizedHost = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            let domains = ruleDomains()
            guard !domains.isEmpty else { return false }
            // 逐级后缀查表，避免对几万条规则做逐条 hasSuffix。
            var labels = normalizedHost.split(separator: ".")
            while labels.count >= 2 {
                if domains.contains(labels.joined(separator: ".")) { return true }
                labels.removeFirst()
            }
            return false
        }

        private func isHLSPlaylistURL(_ url: URL) -> Bool {
            url.pathExtension.lowercased() == "m3u8"
        }

        private func isHLSPlaylistMIME(_ mime: String) -> Bool {
            let value = mime.lowercased().split(separator: ";", maxSplits: 1).first.map(String.init) ?? mime.lowercased()
            return ["application/vnd.apple.mpegurl", "application/x-mpegurl", "audio/mpegurl", "audio/x-mpegurl"].contains(value)
        }

        private func shouldBlock(_ url: URL, isNewWindow: Bool, isMainFrame: Bool) -> Bool {
            if isNewWindow && isPopupBlockingEnabled {
                AppDiagnostics.shared.log("ADBLOCK", "已拦截弹窗 url=\(AppDiagnostics.safeURL(url))")
                return true
            }
            if isMainFrame, isAdRedirectBlockingEnabled, let host = url.host, isBlockedAdDomain(host) {
                AppDiagnostics.shared.log("ADBLOCK", "已拦截广告域名跳转 host=\(host)")
                return true
            }
            return false
        }

        private func capture(_ url: URL, isDirectVideo: Bool) {
            AppDiagnostics.shared.log("SNIFF", "捕获\(isDirectVideo ? "普通视频" : "HLS")候选 url=\(AppDiagnostics.safeURL(url))")
            guard let webView else {
                onCapture(url, [], isDirectVideo)
                return
            }
            webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
                DispatchQueue.main.async { self?.onCapture(url, cookies, isDirectVideo) }
            }
        }

        @objc func refreshPage() {
            controller.reload()
            webView?.scrollView.refreshControl?.endRefreshing()
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            if message.name == "newTab" {
                guard let value = message.body as? String, let url = URL(string: value),
                      ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else { return }
                if isPopupBlockingEnabled {
                    AppDiagnostics.shared.log("ADBLOCK", "已拦截 window.open 弹窗 url=\(AppDiagnostics.safeURL(url))")
                    return
                }
                AppDiagnostics.shared.log("TAB", "window.open 已转入应用标签 url=\(AppDiagnostics.safeURL(url))")
                onNewTab(url)
                return
            }
            guard ["hls", "video"].contains(message.name),
                  let value = message.body as? String,
                  let url = URL(string: value) else { return }
            capture(url, isDirectVideo: message.name == "video")
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            guard let url = navigationAction.request.url else {
                decisionHandler(.cancel)
                return
            }
            let isNewWindow = navigationAction.targetFrame == nil
            let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
            if isSniffingEnabled, isMainFrame, isHLSPlaylistURL(url) {
                // Sniffing is observational: never cancel a page's own HLS navigation.
                AppDiagnostics.shared.log("SNIFF", "捕获 HLS 主文档导航（保持网页原生播放） url=\(AppDiagnostics.safeURL(url))")
                capture(url, isDirectVideo: false)
            }
            if isVideoSniffingEnabled, isMainFrame,
               ["mp4", "m4v", "mov", "webm", "mkv", "avi"].contains(url.pathExtension.lowercased()) {
                capture(url, isDirectVideo: true)
            }
            if shouldBlock(url, isNewWindow: isNewWindow, isMainFrame: isMainFrame) {
                decisionHandler(.cancel)
                return
            }
            if isMainFrame, isDesktopMode, stripMobilePrefix,
               let host = url.host?.lowercased(), host.hasPrefix("m."),
               var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                components.host = String(host.dropFirst(2))
                if let target = components.url {
                    AppDiagnostics.shared.log("NAV", "桌面版移除移动站前缀：\(host) → \(target.host ?? "")")
                    if isNewWindow {
                        onNewTab(target)
                    } else {
                        var request = navigationAction.request
                        request.url = target
                        webView.load(request)
                    }
                    decisionHandler(.cancel)
                    return
                }
            }
            if isNewWindow {
                AppDiagnostics.shared.log("TAB", "网页请求在新标签打开 url=\(AppDiagnostics.safeURL(url))")
                onNewTab(url)
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }

        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            guard navigationAction.targetFrame == nil else { return nil }
            if let url = navigationAction.request.url {
                AppDiagnostics.shared.log("NAV", "拒绝创建独立网页窗口（已由导航策略转入当前标签） url=\(AppDiagnostics.safeURL(url))")
            }
            // Returning the existing webView here is invalid: WebKit expects a
            // newly-created view using the supplied configuration, or nil.
            return nil
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationResponse: WKNavigationResponse,
            decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
        ) {
            if navigationResponse.isForMainFrame {
                let mime = navigationResponse.response.mimeType ?? "未知"
                let responseURL = navigationResponse.response.url
                AppDiagnostics.shared.log("RESPONSE", "主文档响应 mime=\(mime) url=\(AppDiagnostics.safeURL(responseURL))")
                if isSniffingEnabled, isHLSPlaylistMIME(mime), let responseURL {
                    AppDiagnostics.shared.log("SNIFF", "主文档响应识别为 HLS mime=\(mime)（允许网页原生处理）")
                    capture(responseURL, isDirectVideo: false)
                }
                if isVideoSniffingEnabled, ["video/mp4", "video/quicktime", "video/webm", "video/x-m4v", "video/x-msvideo", "video/x-matroska"].contains(mime.lowercased()), let responseURL {
                    capture(responseURL, isDirectVideo: true)
                }
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            controller.recordStage("开始加载", view: webView)
            controller.update(webView)
        }

        func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
            AppDiagnostics.shared.log("NAV", "服务器重定向 url=\(AppDiagnostics.safeURL(webView.url))")
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            controller.recordStage("页面开始呈现", view: webView)
            controller.markContentPresented()
            controller.update(webView)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            controller.navigationFinished(webView)
            webView.evaluateJavaScript("document.documentElement.style.zoom = '\(zoomLevel)'", completionHandler: nil)
            if let url = webView.url, ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
                onAddressChange(url.absoluteString)
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            controller.recordError(error, stage: "页面加载失败", view: webView)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            controller.recordError(error, stage: "连接阶段失败", view: webView)
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            AppDiagnostics.shared.log("WEBKIT", "网页内容进程终止 url=\(AppDiagnostics.safeURL(webView.url))")
            controller.recordStage("网页内容进程终止", view: webView)
            controller.update(webView)
        }
    }
}

private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var delegate: WKScriptMessageHandler?

    init(_ delegate: WKScriptMessageHandler) {
        self.delegate = delegate
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        delegate?.userContentController(userContentController, didReceive: message)
    }
}
