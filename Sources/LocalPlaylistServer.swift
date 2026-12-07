import Foundation
import Network

/// 把过滤后的播放列表通过 127.0.0.1 的 HTTP 暴露出来。
/// AVPlayer 直接吃 file:// 的 m3u8 时，子资源（尤其是远端 AES key）经常拉不动，
/// 表现为一直卡在 unknown；换成 http 提供，就和在线播放走同一套请求路径了。
final class LocalPlaylistServer {
    static let shared = LocalPlaylistServer()

    private let queue = DispatchQueue(label: "app.hls.localplaylist")
    private var listener: NWListener?
    private var bodies: [String: String] = [:]
    private var currentPort: UInt16 = 0

    /// 返回可播放的本地地址；端口没起来时返回 nil，调用方回退到文件地址。
    func url(forPlaylist body: String, id: String) -> URL? {
        ensureStarted()
        guard currentPort != 0 else { return nil }
        let path = "/" + id + ".m3u8"
        queue.sync { bodies[path] = body }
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
                        ready.signal()
                    case .failed, .cancelled:
                        self.currentPort = 0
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

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, _ in
            guard let self,
                  let data,
                  let text = String(data: data, encoding: .utf8),
                  let requestLine = text.split(separator: "\r\n").first else {
                connection.cancel()
                return
            }
            let parts = requestLine.split(separator: " ")
            let path = parts.count > 1 ? String(parts[1]) : "/"
            guard let body = self.bodies[path] else {
                let notFound = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(notFound.utf8), completion: .contentProcessed { _ in connection.cancel() })
                return
            }
            let payload = Data(body.utf8)
            var head = "HTTP/1.1 200 OK\r\n"
            head += "Content-Type: application/vnd.apple.mpegurl\r\n"
            head += "Content-Length: \(payload.count)\r\n"
            head += "Connection: close\r\n\r\n"
            var response = Data(head.utf8)
            response.append(payload)
            connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}
