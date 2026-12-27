import Foundation
import ImageIO
import ZIPFoundation

public enum EPUBError: Error, LocalizedError {
    case invalid, encrypted, fixedLayout, tooLarge, missingChapter, invalidXML
    public var errorDescription: String? {
        switch self {
        case .invalid: "无法识别这本 EPUB。请检查文件是否完整。"
        case .encrypted: "这本 EPUB 包含加密资源。请使用无加密的版本。"
        case .fixedLayout: "暂不支持固定版式 EPUB，请选择流式版本。"
        case .tooLarge: "EPUB 超出限制。原件最大 50 MB，单章最大 4 MB。"
        case .missingChapter: "找不到章节正文。请检查书籍文件或从目录打开另一章。"
        case .invalidXML: "章节或书目格式有误，无法解析。"
        }
    }
}

public struct EPUBSection: Sendable, Hashable {
    public let path: String
    public let title: String
}

public struct EPUBDestination: Sendable, Hashable {
    public let title: String
    public let section: Int
    public let fragment: String?
}

public struct EPUBBlock: Sendable, Equatable {
    public enum Style: Sendable { case heading, subtitle, body, quote, image }
    public let style: Style
    public let text: String
    public let image: String?
}

public struct EPUBChapter: Sendable {
    public let blocks: [EPUBBlock]
    public let anchors: [String: Int]
}

// All reads are by member name inside a single archive. No filesystem extraction,
// network resolution, publisher script, embedded HTML or CSS is passed to a view.
public actor EPUBBook {
    public static let mime = "application/epub+zip"
    public nonisolated let title: String
    public nonisolated let authors: [String]
    public nonisolated let sections: [EPUBSection]
    public nonisolated let contents: [EPUBDestination]
    public nonisolated let cover: String?
    private let package: PackageArchive
    private let images: Set<String>

    public static func read(_ url: URL) throws -> Data {
        guard url.isFileURL, let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size <= 50_000_000 else { throw EPUBError.tooLarge }
        return try Data(contentsOf: url, options: .mappedIfSafe)
    }

    public init(data: Data) throws {
        let archive = try PackageArchive(data)
        package = archive
        let container = try archive.xml("META-INF/container.xml")
        guard let root = container.first("rootfile")?.attributes["full-path"],
              let opf = resolve(root, from: "") else { throw EPUBError.invalid }
        let book = try archive.xml(opf)
        guard let metadata = book.first("metadata"), let manifest = book.first("manifest"),
              let spine = book.first("spine") else { throw EPUBError.invalid }
        let meta = metadata.children(named: "meta")
        guard !meta.contains(where: { ($0.attributes["property"] == "rendition:layout" && $0.text == "pre-paginated")
            || ($0.attributes["name"] == "fixed-layout" && $0.attributes["content"] == "true") }) else {
            throw EPUBError.fixedLayout
        }
        title = String((metadata.first("title")?.text ?? "").prefix(512))
        authors = metadata.children(named: "creator").prefix(32).map { String($0.text.prefix(160)) }.filter { !$0.isEmpty }
        let oldCover = meta.first { $0.attributes["name"] == "cover" }?.attributes["content"]
        var nav: String?, ncx: String?, jacket: String?
        var files: [String: String] = [:], pictures = Set<String>()
        for item in manifest.children(named: "item") {
            let a = item.attributes
            guard let id = a["id"], !id.isEmpty, let href = a["href"],
                  let path = resolve(href, from: opf) else { continue }
            files[id] = path
            let props = (a["properties"] ?? "").split(separator: " ")
            if props.contains("nav") { nav = path }
            if a["media-type"] == "application/x-dtbncx+xml" || id == spine.attributes["toc"] { ncx = path }
            if ["image/png", "image/jpeg", "image/gif", "image/webp"].contains(a["media-type"] ?? "") {
                pictures.insert(path)
                if id == oldCover || props.contains("cover-image") { jacket = path }
            }
        }
        images = pictures
        cover = jacket
        var paths: [String] = []
        for ref in spine.children(named: "itemref") where ref.attributes["linear"] != "no" {
            if ref.attributes["properties"]?.contains("layout-pre-paginated") == true { throw EPUBError.fixedLayout }
            guard let id = ref.attributes["idref"], let path = files[id], archive.entries[path] != nil else {
                throw EPUBError.missingChapter
            }
            paths.append(path)
        }
        guard !paths.isEmpty, paths.count <= 4096 else { throw EPUBError.invalid }
        var index: [String: Int] = [:]
        for (i, path) in paths.enumerated() where index[path] == nil { index[path] = i }
        var links: [EPUBDestination] = []
        func add(_ label: String?, _ href: String?, from file: String) {
            guard let label, !label.isEmpty, let href, let path = resolve(href, from: file),
                  let i = index[path], links.count < 8192 else { return }
            let fragment = href.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).dropFirst().first
            links.append(EPUBDestination(title: String(label.prefix(256)), section: i,
                                         fragment: fragment.flatMap { String($0).removingPercentEncoding }))
        }
        if let nav, let navigation = try? archive.xml(nav) {
            let lists = navigation.all("nav")
            let toc = lists.first { ($0.attributes["epub:type"] ?? "").split(separator: " ").contains("toc") || $0.attributes["role"] == "doc-toc" } ?? lists.first
            for a in toc?.all("a") ?? [] { add(a.text, a.attributes["href"], from: nav) }
        }
        if links.isEmpty, let ncx, let navigation = try? archive.xml(ncx) {
            for point in navigation.all("navpoint") {
                add(point.children(named: "navlabel").first?.text,
                    point.children(named: "content").first?.attributes["src"], from: ncx)
            }
        }
        let labels = Dictionary(grouping: links, by: \.section)
        let sections = paths.enumerated().map { i, path in
            EPUBSection(path: path, title: labels[i]?.first?.title ?? "第 \(i + 1) 节")
        }
        self.sections = sections
        contents = sections.enumerated().flatMap { i, section in
            labels[i] ?? [EPUBDestination(title: section.title, section: i, fragment: nil)]
        }
    }

    public func chapter(_ index: Int) throws -> EPUBChapter {
        guard sections.indices.contains(index) else { throw EPUBError.missingChapter }
        try Task.checkCancellation()
        let path = sections[index].path
        let xml = try package.xml(path)
        guard let body = xml.first("body") else { throw EPUBError.missingChapter }
        var blocks: [EPUBBlock] = [], anchors: [String: Int] = [:], buffer = ""
        func flush(_ style: EPUBBlock.Style) {
            let text = buffer.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            buffer = ""
            // Keep exceptionally long unbroken paragraphs navigable on small screens.
            for chunk in text.chunksForReading {
                blocks.append(EPUBBlock(style: style, text: chunk, image: nil))
            }
        }
        func visit(_ node: XMLNode, _ inherited: EPUBBlock.Style) throws {
            if node.name == "#text" { buffer += node.value; return }
            let attrs = node.attributes
            if ["style","script","iframe","object","audio","video","noscript","form","math"].contains(node.name)
                || attrs["hidden"] != nil || attrs["aria-hidden"] == "true" { return }
            var style = inherited
            switch node.name {
            case "h1","h2": style = .heading
            case "h3","h4","h5","h6": style = .subtitle
            case "blockquote": style = .quote
            default: break
            }
            let boundary = ["div","article","section","p","pre","li","h1","h2","h3","h4","h5","h6","br","hr","figure","figcaption","blockquote","tr","td","img","image"].contains(node.name)
            if boundary { flush(inherited) }
            if let id = attrs["id"] ?? attrs["name"], !id.isEmpty { anchors[id] = blocks.count }
            if node.name == "img" || node.name == "image" {
                let alt = attrs["alt"] ?? ""
                if let src = attrs["src"] ?? attrs["xlink:href"] ?? attrs["href"],
                   let image = resolve(src, from: path), images.contains(image) {
                    blocks.append(EPUBBlock(style: .image, text: alt, image: image))
                } else { buffer += alt }
            } else {
                for child in node.children { try visit(child, style) }
            }
            if boundary { flush(style) }
            if blocks.count > 20000 { throw EPUBError.tooLarge }
        }
        try visit(body, .body)
        flush(.body)
        guard !blocks.isEmpty else { throw EPUBError.missingChapter }
        return EPUBChapter(blocks: blocks, anchors: anchors)
    }

    public func image(_ path: String, maxPixelSize: Int) throws -> CGImage? {
        guard images.contains(path) else { return nil }
        try Task.checkCancellation()
        let data = try package.read(path, limit: 16_000_000)
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int,
              w > 0, h > 0, w <= 24000, h <= 24000, w <= 60_000_000 / h else { return nil }
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                    kCGImageSourceCreateThumbnailWithTransform: true,
                                    kCGImageSourceThumbnailMaxPixelSize: min(maxPixelSize, 2400)]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary)
    }
}

private extension String {
    var chunksForReading: [String] {
        var parts: [String] = []
        var pending = self[...]
        while !pending.isEmpty {
            let end = pending.index(pending.startIndex, offsetBy: 640, limitedBy: pending.endIndex) ?? pending.endIndex
            parts.append(String(pending[..<end]))
            pending = pending[end...]
        }
        return parts
    }
}

private func resolve(_ href: String, from base: String) -> String? {
    let raw = href.prefix { $0 != "#" && $0 != "?" }
    guard let decoded = String(raw).removingPercentEncoding,
          !decoded.contains(":"), !decoded.contains("\\"), !decoded.hasPrefix("/"),
          !decoded.contains("\0"), decoded.utf8.count <= 2048 else { return nil }
    if decoded.isEmpty { return base.isEmpty ? nil : base }
    var parts = base.split(separator: "/").dropLast().map(String.init)
    for part in decoded.split(separator: "/") where part != "." {
        if part == ".." {
            guard !parts.isEmpty else { return nil }
            parts.removeLast()
        } else { parts.append(String(part)) }
    }
    return parts.joined(separator: "/")
}

private final class PackageArchive {
    let archive: Archive
    var entries: [String: Entry] = [:]
    init(_ data: Data) throws {
        guard data.count <= 50_000_000 else { throw EPUBError.tooLarge }
        guard let zip = try? Archive(data: data, accessMode: .read, pathEncoding: nil) else { throw EPUBError.invalid }
        archive = zip
        var total: UInt64 = 0
        for (i, entry) in zip.enumerated() {
            guard i < 10000, entry.uncompressedSize <= 64_000_000 else { throw EPUBError.tooLarge }
            total += entry.uncompressedSize
            guard total <= 300_000_000 else { throw EPUBError.tooLarge }
            let path = entry.path
            guard !path.hasPrefix("/"), !path.contains("\\"), !path.contains("\0"),
                  !path.split(separator: "/").contains(".."), path.utf8.count <= 2048,
                  entry.type != .symlink else { throw EPUBError.invalid }
            if entry.type == .directory { continue }
            guard entries.updateValue(entry, forKey: path) == nil else { throw EPUBError.invalid }
        }
        guard let mime = try? read("mimetype", limit: 64), String(decoding: mime, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines) == EPUBBook.mime else { throw EPUBError.invalid }
        if entries["META-INF/encryption.xml"] != nil { throw EPUBError.encrypted }
    }

    func read(_ path: String, limit: Int) throws -> Data {
        guard let entry = entries[path] else { throw EPUBError.missingChapter }
        guard entry.uncompressedSize <= limit else { throw EPUBError.tooLarge }
        var data = Data()
        let crc = try archive.extract(entry) { chunk in
            try Task.checkCancellation()
            guard chunk.count <= limit - data.count else { throw EPUBError.tooLarge }
            data.append(chunk)
        }
        guard data.count == entry.uncompressedSize, entry.checksum == crc else { throw EPUBError.invalid }
        return data
    }

    func xml(_ path: String) throws -> XMLNode {
        let data = try read(path, limit: 4_000_000)
        guard var text = String(data: data, encoding: .utf8), !text.contains("\0"),
              text.range(of: "<!ENTITY", options: .caseInsensitive) == nil else { throw EPUBError.invalidXML }
        for (name, value) in ["nbsp":"&#160;", "mdash":"&#8212;", "hellip":"&#8230;", "ldquo":"&#8220;", "rdquo":"&#8221;", "copy":"&#169;"] {
            text = text.replacingOccurrences(of: "&" + name + ";", with: value)
        }
        let parser = XMLParser(data: Data(text.utf8))
        let reader = TreeReader()
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = reader
        guard parser.parse(), reader.stack.count == 1, let root = reader.stack[0].children.first else { throw EPUBError.invalidXML }
        return root
    }
}

private final class XMLNode {
    let name: String
    let attributes: [String: String]
    var value: String
    var children: [XMLNode] = []
    init(_ name: String, _ attributes: [String: String] = [:], _ text: String = "") {
        self.name = name
        self.attributes = attributes
        value = text
    }
    var text: String { (value + children.map(\.text).joined()).trimmingCharacters(in: .whitespacesAndNewlines) }
    func children(named name: String) -> [XMLNode] { children.filter { $0.name == name } }
    func first(_ tag: String) -> XMLNode? {
        if name == tag { return self }
        for child in children { if let node = child.first(tag) { return node } }
        return nil
    }
    func all(_ tag: String) -> [XMLNode] {
        (name == tag ? [self] : []) + children.flatMap { $0.all(tag) }
    }
}

private final class TreeReader: NSObject, XMLParserDelegate {
    var stack = [XMLNode("#root")]
    var count = 0
    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName: String?, attributes attributeDict: [String: String]) {
        count += 1
        guard count <= 50000, stack.count <= 80, !Task.isCancelled else { parser.abortParsing(); return }
        let tag = elementName.split(separator: ":").last?.lowercased() ?? ""
        let node = XMLNode(tag, attributeDict)
        stack.last?.children.append(node)
        stack.append(node)
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard let node = stack.last else { return }
        if let last = node.children.last, last.name == "#text" { last.value += string }
        else { node.children.append(XMLNode("#text", [:], string)) }
    }
    func parser(_ parser: XMLParser, foundCDATA data: Data) {
        self.parser(parser, foundCharacters: String(decoding: data, as: UTF8.self))
    }
    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
        if stack.count > 1 { stack.removeLast() }
    }
}

public struct EPUBLocation: Codable, Equatable, Sendable {
    public let path: String
    public let block: Int
    public let blockCount: Int
    /// Native text views express selections in UTF-16. Old excerpts cover the whole block.
    public let utf16Offset: Int?
    public init(path: String, block: Int, blockCount: Int, utf16Offset: Int? = nil) {
        self.path = path
        self.block = block
        self.blockCount = blockCount
        self.utf16Offset = utf16Offset
    }

    public func range(of quote: String, in text: String) -> NSRange? {
        let start = utf16Offset ?? 0, length = quote.utf16.count, count = text.utf16.count
        guard start >= 0, start <= count, length > 0, length <= count - start,
              utf16Offset != nil || length == count else { return nil }
        let range = NSRange(location: start, length: length)
        guard let indices = Range(range, in: text), text[indices].utf16.elementsEqual(quote.utf16) else { return nil }
        return range
    }
}
