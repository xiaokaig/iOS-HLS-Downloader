import UIKit

/// 把整本书的正文排成"页"。用 NSLayoutManager 逐页添加 textContainer，
/// 每个容器装下的 glyph 范围就是一页——这是 iOS 上做真分页的标准做法。
final class EPUBPager {
    private(set) var pageRanges: [NSRange] = []
    /// 每章标题落在整篇里的字符偏移，用来做目录跳转。
    private(set) var chapterOffsets: [Int] = []
    private(set) var containers: [NSTextContainer] = []
    private(set) var pageSize: CGSize = .zero
    private(set) var chapters: [EPUBChapter] = []

    private let storage = NSTextStorage()
    private let layout = NSLayoutManager()
    private var textLength = 0

    var pageCount: Int { pageRanges.count }

    func build(chapters: [EPUBChapter], fontSize: CGFloat, pageSize: CGSize, textColor: UIColor) {
        self.pageSize = pageSize
        self.chapters = chapters
        containers = []
        pageRanges = []
        chapterOffsets = []

        let text = NSMutableAttributedString()
        textLength = 0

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

        for chapter in chapters {
            chapterOffsets.append(textLength)
            if textLength > 0 {
                let gap = "\n\n"
                text.append(NSAttributedString(string: gap, attributes: bodyAttributes))
                textLength += (gap as NSString).length
            }
            let title = chapter.title + "\n"
            text.append(NSAttributedString(string: title, attributes: titleAttributes))
            textLength += (title as NSString).length

            let body = chapter.text
                .components(separatedBy: "\n\n")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            text.append(NSAttributedString(string: body + "\n", attributes: bodyAttributes))
            textLength += (body as NSString).length + 1
        }

        storage.setAttributedString(text)
        storage.addLayoutManager(layout)
        layout.delegate = nil

        var glyph = 0
        let total = layout.numberOfGlyphs
        var guardCount = 0
        while glyph < total, guardCount < 12_000 {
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

    /// 第几页包含这个字符偏移。
    func pageIndex(forCharacterOffset offset: Int) -> Int {
        guard !pageRanges.isEmpty else { return 0 }
        let location = min(max(offset, 0), max(textLength - 1, 0))
        var low = 0
        var high = pageRanges.count - 1
        while low < high {
            let mid = (low + high) / 2
            if NSMaxRange(pageRanges[mid]) <= location {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return low
    }

    func characterOffset(ofPage index: Int) -> Int {
        guard index >= 0, index < pageRanges.count else { return 0 }
        return pageRanges[index].location
    }

    func pageIndex(forChapter chapter: Int) -> Int {
        guard chapter >= 0, chapter < chapterOffsets.count else { return 0 }
        return pageIndex(forCharacterOffset: chapterOffsets[chapter])
    }

    func chapterIndex(forPage index: Int) -> Int {
        guard !chapterOffsets.isEmpty else { return 0 }
        let offset = characterOffset(ofPage: index)
        var result = 0
        for (i, start) in chapterOffsets.enumerated() where start <= offset {
            result = i
        }
        return min(result, chapterOffsets.count - 1)
    }

    func chapterTitle(at page: Int) -> String {
        let index = chapterIndex(forPage: page)
        guard index >= 0, index < chapters.count else { return "" }
        return chapters[index].title
    }
}
