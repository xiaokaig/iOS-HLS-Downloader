import SwiftUI
import UniformTypeIdentifiers

/// 导出书签用的文件包装，交给 `.fileExporter` 存成 .html。
struct BookmarkHTMLDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.html] }

    var text: String

    init(text: String) {
        self.text = text
    }

    init(configuration: ReadConfiguration) throws {
        let data = configuration.file.regularFileContents ?? Data()
        text = String(data: data, encoding: .utf8) ?? ""
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}
