import Foundation

/// 书签在 App 与浏览器之间搬运：读写 Netscape Bookmark 文件的 HTML。
/// Safari、Chrome、Edge、Firefox 导出的都是这个格式，互通不需要额外转换。
enum BookmarkTransfer {
    struct ImportedItem {
        let title: String
        let url: String
        let folder: String?
    }

    static func parseHTML(_ text: String) -> [ImportedItem] {
        var items: [ImportedItem] = []
        var depth = 0
        var folderByDepth: [Int: String] = [:]
        var pendingFolder: String?

        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }

            if let name = firstMatch(in: line, pattern: "<H3[^>]*>(.*?)</H3>") {
                pendingFolder = decodeEntities(stripTags(name))
            }

            if line.contains("<DL") {
                depth += 1
                if let folder = pendingFolder {
                    folderByDepth[depth] = folder
                    pendingFolder = nil
                }
                continue
            }

            if line.contains("</DL>") {
                folderByDepth[depth] = nil
                depth = max(0, depth - 1)
                continue
            }

            if line.contains("<DT><A") || line.contains("<DT> <A") || line.contains("<A HREF") {
                guard let href = firstMatch(in: line, pattern: "HREF=\"([^\"]+)\""),
                      let url = URL(string: href), let scheme = url.scheme?.lowercased(),
                      scheme == "http" || scheme == "https" else { continue }
                let rawTitle = firstMatch(in: line, pattern: ">(.*?)</A>") ?? ""
                let title = decodeEntities(stripTags(rawTitle))
                items.append(
                    ImportedItem(
                        title: title.isEmpty ? href : title,
                        url: href,
                        folder: folderByDepth[depth]
                    )
                )
            }
        }
        return items
    }

    /// 生成 Netscape Bookmark 文件，能把书签导回浏览器。
    static func exportHTML(bookmarks: [BrowserBookmark], folders: [BrowserBookmarkFolder]) -> String {
        var lines: [String] = [
            "<!DOCTYPE NETSCAPE-Bookmark-file-1>",
            "<!-- Exported by HLS Downloader -->",
            "<META HTTP-EQUIV=\"Content-Type\" CONTENT=\"text/html; charset=UTF-8\">",
            "<TITLE>Bookmarks</TITLE>",
            "<H1>Bookmarks</H1>",
            "<DL><p>"
        ]
        for folder in folders {
            let items = bookmarks.filter { $0.folderID == folder.id }
            guard !items.isEmpty else { continue }
            lines.append("    <DT><H3>\(escape(folder.name))</H3>")
            lines.append("    <DL><p>")
            for bookmark in items {
                lines.append("        <DT><A HREF=\"\(escape(bookmark.url))\">\(escape(bookmark.title))</A>")
            }
            lines.append("    </DL><p>")
        }
        for bookmark in bookmarks where bookmark.folderID == nil {
            lines.append("    <DT><A HREF=\"\(escape(bookmark.url))\">\(escape(bookmark.title))</A>")
        }
        lines.append("</DL><p>")
        return lines.joined(separator: "\n")
    }

    private static func firstMatch(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }

    private static func stripTags(_ value: String) -> String {
        value.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
    }

    private static func decodeEntities(_ value: String) -> String {
        var result = value
        let entities: [String: String] = [
            "&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&#39;": "'", "&nbsp;": " "
        ]
        // &amp; 最后处理，避免二次解码。
        for (key, replacement) in entities where key != "&amp;" {
            result = result.replacingOccurrences(of: key, with: replacement)
        }
        result = result.replacingOccurrences(of: "&amp;", with: "&")
        return result
    }

    private static func escape(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
