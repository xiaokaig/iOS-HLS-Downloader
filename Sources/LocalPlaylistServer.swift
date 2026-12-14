import Foundation
import Network

/// 把播放列表和分片通过 127.0.0.1 的 HTTP 暴露出来。
///
/// 两种用途：
/// 1. 过滤后的播放列表 —— AVPlayer 直接吃 file:// 的 m3u8 时，子资源（尤其是远端 AES key）
///    经常拉不动，表现为一直卡在 unknown；换成 http 提供就和在线播放走同一套请求路径了。
/// 2. 分片缓存 —— `/seg/<key>` 命中磁盘直接发文件（支持 Range），未命中才回源下载。
final class LocalPlaylistServer: @unchecked Sendable {
    static let shared = LocalPlaylistServer()

    private let queue = DispatchQueue(label: "app.hls.localplaylist")
    /// 分片响应放在并发队列上做：串行队列里读几 MB 文件 + 拼包，
    /// 3 倍速时 AVPlayer 连着要几片，会互相排队，表现就是「有缓存也卡缓冲」。
    private let ioQueue = DispatchQueue(label: "app.hls.localplaylist.io", qos: .userInitiated, attributes: .concurrent)
    private var listener: NWListener?
    private var bodies: [String: String] = [:]
    /// 最近写入过的列表顺序，超过 10 个就淘汰最早的（整集列表一个有几百 KB）。
    private var bodyOrder: [String] = []
    private var currentPort: UInt16 = 0

    /// 本地服务根地址，形如 http://127.0.0.1:53211；没起来时返回 nil。
    var baseURL: URL? {
        // 监听器就绪是异步的：冷启动那几百毫秒里直接返回 nil，
        // 会让这条链接整个会话都放弃缓存。这里等一小会儿再判失败。
        for _ in 0..<4 {
            ensureStarted()
            if currentPort != 0 {
                return URL(string: "http://127.0.0.1:\(currentPort)")
            }
            Thread.sleep(forTimeInterval: 0.35)
        }
        return nil
    }

    /// 日志要从队列线程写，AppDiagnostics 是主线程隔离的，统一转一次。
    private func log(_ message: String) {
        Task { @MainActor in AppDiagnostics.shared.log("CACHE", message) }
    }

    /// 返回可播放的本地地址；端口没起来时返回 nil，调用方回退到文件地址。
    func url(forPlaylist body: String, id: String) -> URL? {
        ensureStarted()
        guard currentPort != 0 else { return nil }
        let path = "/pl/" + id + ".m3u8"
        queue.sync {
            bodies[path] = body
            bodyOrder.removeAll { $0 == path }
            bodyOrder.append(path)
            while bodyOrder.count > 10 {
                bodies.removeValue(forKey: bodyOrder.removeFirst())
            }
        }
        return URL(string: "http://127.0.0.1:\(currentPort)\(path)")
    }

    private func ensureStarted() {
        let ready = DispatchSemaphore(value: 0)
        var failed = false
        queue.sync {
            if listener != nil { ready.signal(); return }
            do {
                let parameters = NWParameters.tcp
                parameters.allowLocalEndpointReuse = true
                // 只绑回环，不对外暴露。
                parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
                let listener = try NWListener(using: parameters)
                listener.stateUpdateHandler = { [weak self] state in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        self.currentPort = listener.port?.rawValue ?? 0
                        self.log("本地服务就绪：端口 \(self.currentPort)")
                        ready.signal()
                    case .failed(let error):
                        self.log("本地服务启动失败：\(error.localizedDescription)")
                        self.currentPort = 0
                        self.listener = nil
                        ready.signal()
                    case .cancelled:
                        self.log("本地服务已关闭")
                        self.currentPort = 0
                        // 置空才能让下一次调用重新起监听；否则一旦首启失败，
                        // 整个会话里所有分片代理都会直接返回 nil。
                        self.listener = nil
                        ready.signal()
                    default:
                        break
                    }
                }
                listener.newConnectionHandler = { [weak self] connection in
                    self?.handle(connection)
                }
                listener.start(queue: queue)
                self.listener = listener
            } catch {
                failed = true
                ready.signal()
            }
        }
        if failed { return }
        _ = ready.wait(timeout: .now() + 3)
    }

    // MARK: - 请求处理

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        // 头部可能分几次到（尤其带多条请求头时），攒到空行为止，最多 32KB。
        readRequestHead(on: connection, buffer: Data())
    }

    private func readRequestHead(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            let hasHeadEnd = buffer.range(of: Data("\r\n\r\n".utf8)) != nil
            let hasBody = buffer.range(of: Data("\n\n".utf8)) != nil && !hasHeadEnd
            if error != nil || (buffer.isEmpty && isComplete) || buffer.count > 32768 {
                connection.cancel()
                return
            }
            if !hasHeadEnd && !hasBody && !isComplete {
                self.readRequestHead(on: connection, buffer: buffer)
                return
            }
            guard let text = String(data: buffer, encoding: .utf8) else {
                connection.cancel()
                return
            }
            let lines = text.components(separatedBy: "\r\n")
            guard let requestLine = lines.first else {
                connection.cancel()
                return
            }
            let parts = requestLine.split(separator: " ")
            guard parts.count >= 2 else {
                connection.cancel()
                return
            }
            let method = String(parts[0])
            let rawPath = String(parts[1])
            let path = rawPath.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? rawPath
            var rangeHeader: String?
            for line in lines.dropFirst() {
                if line.isEmpty { break }
                if line.lowercased().hasPrefix("range:") {
                    rangeHeader = line.split(separator: ":", maxSplits: 1)
                        .last
                        .map { $0.trimmingCharacters(in: .whitespaces) }
                }
            }
            self.route(method: method, path: path, rangeHeader: rangeHeader, connection: connection)
        }
    }

    private func route(method: String, path: String, rangeHeader: String?, connection: NWConnection) {
        if path.hasPrefix("/pl/") {
            guard let body = bodies[path] else {
                self.log("本地列表请求未命中：\(path)")
                send404(connection)
                return
            }
            self.log("本地列表请求命中：\(path) \(body.utf8.count) 字节")
            send(
                data: Data(body.utf8),
                contentType: "application/vnd.apple.mpegurl",
                method: method,
                rangeHeader: nil,
                connection: connection
            )
            return
        }
        // 分片单独走并发队列，别和列表请求、别的分片挤在一条串行队列上。
        ioQueue.async { [weak self] in
            self?.routeSegment(method: method, path: path, rangeHeader: rangeHeader, connection: connection)
        }
    }

    private func routeSegment(method: String, path: String, rangeHeader: String?, connection: NWConnection) {
        let cache = HLSSegmentCache.shared
        let key: String
        let isKey: Bool
        if path.hasPrefix("/seg/") {
            key = String(path.dropFirst(5))
            isKey = false
        } else if path.hasPrefix("/key/") {
            key = String(path.dropFirst(5))
            isKey = true
        } else {
            send404(connection)
            return
        }
        guard !key.isEmpty else {
            send404(connection)
            return
        }

        if !isKey { cache.noteServed(key) }
        if let file = cache.cachedFile(for: key) {
            sendFile(file, key: key, isKey: isKey, method: method, rangeHeader: rangeHeader, connection: connection)
            if !isKey { cache.prefetch(after: key) }
            return
        }

        // 未命中：回源下载。下载完成后再回到 server 队列上发响应。
        cache.localFile(for: key) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let file):
                self.sendFile(file, key: key, isKey: isKey, method: method, rangeHeader: rangeHeader, connection: connection)
                if !isKey { cache.prefetch(after: key) }
            case .failure:
                self.send404(connection)
            }
        }
    }

    // MARK: - 响应

    private func sendFile(
        _ url: URL,
        key: String,
        isKey: Bool,
        method: String,
        rangeHeader: String?,
        connection: NWConnection
    ) {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else {
            send404(connection)
            return
        }
        let remoteExtension = HLSSegmentCache.shared.remote(for: key)?.pathExtension.lowercased() ?? ""
        let contentType: String
        if isKey {
            contentType = "application/octet-stream"
        } else {
            switch remoteExtension {
            case "ts": contentType = "video/mp2t"
            case "m4s", "mp4": contentType = "video/mp4"
            case "aac": contentType = "audio/aac"
            case "m3u8": contentType = "application/vnd.apple.mpegurl"
            default: contentType = "application/octet-stream"
            }
        }
        send(data: data, contentType: contentType, method: method, rangeHeader: rangeHeader, connection: connection)
    }

    private func send(
        data: Data,
        contentType: String,
        method: String,
        rangeHeader: String?,
        connection: NWConnection
    ) {
        let total = data.count
        let headOnly = method.uppercased() == "HEAD"

        if let rangeHeader, let range = parseRange(rangeHeader, total: total) {
            let slice = data.subdata(in: range)
            var head = "HTTP/1.1 206 Partial Content\r\n"
            head += "Content-Type: \(contentType)\r\n"
            head += "Accept-Ranges: bytes\r\n"
            head += "Content-Range: bytes \(range.lowerBound)-\(range.upperBound - 1)/\(total)\r\n"
            head += "Content-Length: \(slice.count)\r\n"
            head += "Connection: close\r\n\r\n"
            var response = Data(head.utf8)
            if !headOnly { response.append(slice) }
            sendRaw(response, connection: connection)
            return
        }

        var head = "HTTP/1.1 200 OK\r\n"
        head += "Content-Type: \(contentType)\r\n"
        head += "Accept-Ranges: bytes\r\n"
        head += "Content-Length: \(total)\r\n"
        head += "Connection: close\r\n\r\n"
        var response = Data(head.utf8)
        if !headOnly { response.append(data) }
        sendRaw(response, connection: connection)
    }

    private func send404(_ connection: NWConnection) {
        let body = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        sendRaw(Data(body.utf8), connection: connection)
    }

    private func sendRaw(_ data: Data, connection: NWConnection) {
        // 播放列表动辄几百 KB（整集 5000 多片）。一次性 send 后立刻 cancel，
        // 尾部可能还没交给 TCP 就被关掉，AVPlayer 拿到截断的 m3u8 会直接判 failed。
        // 这里分块发，最后用一次空的 isComplete 结束消息，再关连接。
        let chunkSize = 64 * 1024
        var offset = 0
        while offset < data.count {
            let end = min(offset + chunkSize, data.count)
            connection.send(
                content: data.subdata(in: offset..<end),
                completion: .contentProcessed { _ in }
            )
            offset = end
        }
        connection.send(
            content: nil,
            contentContext: .defaultMessage,
            isComplete: true,
            completion: .contentProcessed { _ in connection.cancel() }
        )
    }

    /// 只处理单段 Range：`bytes=0-1023`、`bytes=1024-`、`bytes=-1024`。
    private func parseRange(_ header: String, total: Int) -> Range<Int>? {
        guard total > 0 else { return nil }
        let value = header.lowercased().replacingOccurrences(of: "bytes=", with: "")
        guard !value.contains(",") else { return nil }
        let parts = value.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let startText = parts[0].trimmingCharacters(in: .whitespaces)
        let endText = parts[1].trimmingCharacters(in: .whitespaces)
        if startText.isEmpty {
            // 末尾 N 字节
            guard let length = Int(endText), length > 0 else { return nil }
            let start = max(total - length, 0)
            return start..<total
        }
        guard let start = Int(startText), start < total else { return nil }
        let end = endText.isEmpty ? total : min((Int(endText) ?? total - 1) + 1, total)
        guard end > start else { return nil }
        return start..<end
    }
}
