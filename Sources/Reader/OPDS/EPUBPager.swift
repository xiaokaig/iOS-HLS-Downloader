import UIKit

/// 单章分页器。
/// 整本一次性分页对几十万字的书是灾难：几百万字符进一个 NSTextStorage，
/// 分页要几分钟、内存也顶不住。所以每次只排一章，翻到章末再排下一章。
final class ChapterPager {
    private(set) var pageRanges: [NSRange] = []
    private(set) var containers: [NSTextContainer] = []
    private(set) var pageSize: CGSize = .zero

    private let storage = NSTextStorage()
    private let layout = NSLayoutManager()

    var pageCount: Int { pageRanges.count }

    func build(title: String, text: String, fontSize: CGFloat, pageSize: CGSize, textColor: UIColor) {
        self.pageSize = pageSize
        containers = []
        pageRanges = []

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 9
        paragraph.paragraphSpacing = 12
        paragraph.firstLineHeadIndent = fontSize * 2
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.hyphenationFactor = 0

        let bodyAttributes: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: fontSize),
            .foregroundColor: textColor,
            .paragraphStyle: paragraph
        ]

        let titleParagraph = NSMutableParagraphStyle()
        titleParagraph.lineSpacing = 6
        titleParagraph.paragraphSpacing = fontSize
        titleParagraph.lineBreakMode = .byWordWrapping
        let titleAttributes: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: fontSize + 5, weight: .semibold),
            .foregroundColor: textColor,
            .paragraphStyle: titleParagraph
        ]

        let composed = NSMutableAttributedString()
        let heading = title.trimmingCharacters(in: .whitespacesAndNewlines) + "\n"
        composed.append(NSAttributedString(string: heading, attributes: titleAttributes))

        var paragraphs = text
            .components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        // 有些 ebook 的正文第一段又写了一遍章节名，标题已经单独排过，这里去掉免得重复。
        if let first = paragraphs.first,
           first == title.trimmingCharacters(in: .whitespacesAndNewlines) {
            paragraphs.removeFirst()
        }
        let body = paragraphs.joined(separator: "\n")
        composed.append(NSAttributedString(string: body + "\n", attributes: bodyAttributes))

        storage.setAttributedString(composed)
        storage.addLayoutManager(layout)
        layout.delegate = nil

        var glyph = 0
        let total = layout.numberOfGlyphs
        var guardCount = 0
        while glyph < total, guardCount < 4_000 {
            guardCount += 1
            let container = NSTextContainer(size: pageSize)
            container.lineFragmentPadding = 0
            container.maximumNumberOfLines = 0
            container.lineBreakMode = .byWordWrapping
            container.widthTracksTextView = false
            container.heightTracksTextView = false
            layout.addTextContainer(container)

            let range = layout.glyphRange(for: container)
            guard range.length > 0 else { break }
            containers.append(container)
            pageRanges.append(range)
            glyph = NSMaxRange(range)
        }
    }
}
