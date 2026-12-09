import CoreText
import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// 在把 DOCX 交给 LibreOffice 之前做一层「Word 兼容」预处理。
///
/// 起因是两类真实的转换差异：
///  1. 页眉用 `w:ptab`（位置制表符）把公司名推到右边距，LibreOffice 导入时会忽略，
///     结果蓝字停在页面中间。这里把它换成真正的右对齐制表位。
///  2. 文档正文用「仿宋 / 宋体」，macOS 没有这两个字体时引擎会回退到无衬线字体，
///     行高被放大，1.5 倍行距从 31.2pt 变成 46.8pt，整篇多出一页，
///     页眉页脚自然全部错位。这里把缺失字体映射到系统自带的等效字体，
///     并按 Word / WPS 的网格规则把比例行距折成固定行高。
///
/// 只处理明确有问题的部分：无图片、无表格、有文档网格、且确实发生了字体替换的段落。
enum DocxCompat {
    static let defaultsKey = "DocxCompatibility"

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: defaultsKey) as? Bool ?? true
    }

    /// 中文名 → macOS 自带字体。只在原字体不可用时替换。
    private static let fontFallbacks: [String: String] = [
        "仿宋": "Songti SC",
        "FangSong": "Songti SC",
        "仿宋_GB2312": "Songti SC",
        "宋体": "Songti SC",
        "SimSun": "Songti SC",
        "新宋体": "Songti SC",
        "NSimSun": "Songti SC",
        "黑体": "PingFang SC",
        "SimHei": "PingFang SC",
        "楷体": "Kaiti SC",
        "KaiTi": "Kaiti SC",
        "楷体_GB2312": "Kaiti SC",
    ]

    private static let wNS = "http://schemas.openxmlformats.org/wordprocessingml/2006/main"

    /// 预处理结果（用于日志）。
    struct Report {
        var tabs = 0
        var fonts = 0
        var spacing = 0
        var summary: String {
            "compat tabs=\(tabs) fonts=\(fonts) spacing=\(spacing)"
        }
    }

    /// 把 input（.docx）处理成 output（.docx）。失败时抛错，调用方回退用原文件。
    @discardableResult
    static func prepare(input: URL, output: URL, scratch: URL) throws -> Report {
        let fm = FileManager.default
        let work = scratch.appendingPathComponent("docx-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: work) }
        try fm.createDirectory(at: work, withIntermediateDirectories: true)

        // 解包
        try run("/usr/bin/ditto", ["-x", "-k", input.path, work.path])

        var report = Report()
        let wordDir = work.appendingPathComponent("word", isDirectory: true)
        let textWidth = textWidthTwips(in: wordDir) ?? 8306

        let xmlFiles = (try? fm.contentsOfDirectory(atPath: wordDir.path)) ?? []
        for name in xmlFiles where name.hasSuffix(".xml") {
            let url = wordDir.appendingPathComponent(name)
            guard let doc = try? XMLDocument(contentsOf: url, options: []),
                  let root = doc.rootElement() else { continue }

            let fontsBefore = report.fonts
            let tabsBefore = report.tabs
            let spacingBefore = report.spacing
            fixPositionalTabs(root: root, width: textWidth, report: &report)
            mapMissingFonts(root: root, report: &report)
            if name == "document.xml" {
                normalizeGridSpacing(root: root, remappedFonts: report.fonts > fontsBefore,
                                     report: &report)
            }
            if report.fonts > fontsBefore || report.tabs > tabsBefore || report.spacing > spacingBefore {
                guard let data = try? doc.xmlData(options: [.nodePreserveWhitespace]) else { continue }
                try data.write(to: url, options: .atomic)
            }
        }

        let hasChanges = report.tabs + report.fonts + report.spacing > 0
        guard hasChanges else { throw CocoaError(.fileReadNoSuchFile) }

        // 重新打包（用 ditto 保持 zip 结构）
        try? fm.removeItem(at: output)
        try run("/usr/bin/ditto", ["-c", "-k", "--norsrc", work.path, output.path])
        return report
    }

    // MARK: - 位置制表符

    private static func fixPositionalTabs(root: XMLElement, width: Int, report: inout Report) {
        guard let nodes = try? root.nodes(forXPath: ".//*[local-name()='ptab']") else { return }
        for node in nodes {
            guard let ptab = node as? XMLElement,
                  let run = ptab.parent as? XMLElement,
                  run.localName == "r" else { continue }

            // 只处理「推到右边距」这一种
            let alignment = ptab.attribute(forName: "w:alignment")?.stringValue
                ?? ptab.attribute(forName: "alignment")?.stringValue
            let relative = ptab.attribute(forName: "w:relativeTo")?.stringValue
                ?? ptab.attribute(forName: "relativeTo")?.stringValue
            guard alignment == "right", relative == "margin" || relative == nil else { continue }

            // 换成普通制表符
            let tab = XMLElement(name: "w:tab")
            if let index = run.children?.firstIndex(where: { $0 === ptab }) {
                run.removeChild(at: index)
            }
            run.addChild(tab)

            // 找到最近的 w:p，补一个右对齐制表位
            var paragraph = run.parent as? XMLElement
            while let current = paragraph, current.localName != "p" {
                paragraph = current.parent as? XMLElement
            }
            guard let paragraph else { continue }
            ensureRightTabStop(paragraph: paragraph, width: width)
            report.tabs += 1
        }
    }

    private static func ensureRightTabStop(paragraph: XMLElement, width: Int) {
        var pPr = paragraph.elements(forName: "w:pPr").first
        if pPr == nil {
            pPr = XMLElement(name: "w:pPr")
            paragraph.insertChild(pPr!, at: 0)
        }
        var tabs = pPr!.elements(forName: "w:tabs").first
        if tabs == nil {
            tabs = XMLElement(name: "w:tabs")
            pPr!.insertChild(tabs!, at: 0)
        }
        let target = String(width)
        let existing = tabs!.elements(forName: "w:tab")
        if existing.contains(where: {
            $0.attribute(forName: "w:val")?.stringValue == "right" &&
            $0.attribute(forName: "w:pos")?.stringValue == target
        }) { return }
        let tab = XMLElement(name: "w:tab")
        tab.addAttribute(XMLNode.attribute(withName: "w:val", stringValue: "right") as! XMLNode)
        tab.addAttribute(XMLNode.attribute(withName: "w:pos", stringValue: target) as! XMLNode)
        tabs!.addChild(tab)
    }

    // MARK: - 字体回退

    private static func mapMissingFonts(root: XMLElement, report: inout Report) {
        guard let nodes = try? root.nodes(forXPath: ".//*[local-name()='rFonts']") else { return }
        for node in nodes {
            guard let fonts = node as? XMLElement else { continue }
            for attrName in ["w:eastAsia", "w:ascii", "w:hAnsi"] {
                guard let attr = fonts.attribute(forName: attrName),
                      let value = attr.stringValue,
                      let fallback = fontFallbacks[value],
                      !isFontAvailable(value) else { continue }
                attr.stringValue = fallback
                report.fonts += 1
            }
        }
    }

    private static func isFontAvailable(_ name: String) -> Bool {
        let font = CTFontCreateWithName(name as CFString, 12, nil)
        let family = CTFontCopyFamilyName(font) as String
        let postscript = CTFontCopyPostScriptName(font) as String
        if family.caseInsensitiveCompare(name) == .orderedSame { return true }
        if postscript.caseInsensitiveCompare(name) == .orderedSame { return true }
        // "宋体" 在某些系统上会解析成 "Songti SC"，也算可用
        let normalized = name.lowercased().replacingOccurrences(of: " ", with: "")
        return family.lowercased().replacingOccurrences(of: " ", with: "").contains(normalized)
    }

    // MARK: - 行距

    /// 文档网格（w:docGrid type=lines）下，Word 会把行高向上取整到网格倍数；
    /// LibreOffice 不这么做，导致行距被字体自带行高放大。
    private static func normalizeGridSpacing(root: XMLElement, remappedFonts: Bool, report: inout Report) {
        guard remappedFonts else { return }
        let pitch = gridPitchTwips(in: root)
        guard pitch > 0 else { return }

        guard let paragraphs = try? root.nodes(forXPath: ".//*[local-name()='p']") else { return }
        for node in paragraphs {
            guard let p = node as? XMLElement else { continue }
            // 跳过表格、图片、文本框里的段落
            if hasAncestor(p, names: ["tbl", "txbxContent"]) { continue }
            let drawings = (try? p.nodes(forXPath: ".//*[local-name()='drawing' or local-name()='pict' or local-name()='object']")) ?? []
            if !drawings.isEmpty { continue }
            guard let spacing = p.elements(forName: "w:pPr").first?
                .elements(forName: "w:spacing").first else { continue }
            guard (spacing.attribute(forName: "w:lineRule")?.stringValue ?? "auto") == "auto",
                  let lineValue = spacing.attribute(forName: "w:line")?.stringValue,
                  let line = Double(lineValue), line >= 240, line <= 720 else { continue }

            let size = maxFontSize(in: p) ?? 21
            let single = size * 1.4
            let units = max(1, Int(ceil((line / 240.0) * single / (Double(pitch) / 20.0))))
            let exact = units * pitch
            guard Double(exact) >= size * 1.2 * 20 else { continue }

            spacing.addAttribute(XMLNode.attribute(withName: "w:line", stringValue: String(exact)) as! XMLNode)
            spacing.addAttribute(XMLNode.attribute(withName: "w:lineRule", stringValue: "exact") as! XMLNode)
            report.spacing += 1
        }
    }

    private static func hasAncestor(_ element: XMLElement, names: Set<String>) -> Bool {
        var current: XMLNode? = element
        while let node = current {
            if let e = node as? XMLElement, names.contains(e.localName ?? "") { return true }
            current = node.parent
        }
        return false
    }

    private static func maxFontSize(in paragraph: XMLElement) -> Double? {
        var sizes: [Double] = []
        if let nodes = try? paragraph.nodes(forXPath: ".//*[local-name()='sz']") {
            for node in nodes {
                guard let e = node as? XMLElement,
                      let v = e.attribute(forName: "w:val")?.stringValue,
                      let half = Double(v) else { continue }
                sizes.append(half / 2)
            }
        }
        return sizes.max()
    }

    private static func gridPitchTwips(in root: XMLElement) -> Int {
        guard let nodes = try? root.nodes(forXPath: ".//*[local-name()='docGrid']") else { return 0 }
        for node in nodes {
            guard let e = node as? XMLElement else { continue }
            let type = e.attribute(forName: "w:type")?.stringValue ?? ""
            let pitch = Int(e.attribute(forName: "w:linePitch")?.stringValue ?? "0") ?? 0
            if type == "lines", pitch > 0 { return pitch }
        }
        return 0
    }

    // MARK: - 页面宽度

    private static func textWidthTwips(in wordDir: URL) -> Int? {
        let url = wordDir.appendingPathComponent("document.xml")
        guard let doc = try? XMLDocument(contentsOf: url, options: []),
              let root = doc.rootElement() else { return nil }
        guard let sections = try? root.nodes(forXPath: ".//*[local-name()='sectPr']"),
              let last = sections.last as? XMLElement else { return nil }
        let pageW = last.elements(forName: "w:pgSz").first?
            .attribute(forName: "w:w")?.stringValue.flatMap(Int.init)
        let margin = last.elements(forName: "w:pgMar").first
        let left = margin?.attribute(forName: "w:left")?.stringValue.flatMap(Int.init) ?? 1800
        let right = margin?.attribute(forName: "w:right")?.stringValue.flatMap(Int.init) ?? 1800
        if let pageW, pageW > left + right { return pageW - left - right }
        return nil
    }

    // MARK: - 进程

    private static func run(_ path: String, _ args: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        let pipe = Pipe()
        process.standardError = pipe
        process.standardOutput = pipe
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let detail = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw EngineError(message: "DOCX 兼容处理失败：\(detail.prefix(200))")
        }
    }
}
