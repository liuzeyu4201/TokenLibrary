import Foundation
import GRDB

public struct EPUBMark: Codable, Identifiable, Equatable, Sendable {
    public enum Color: String, Codable, CaseIterable, Sendable {
        case yellow, green, blue, pink
    }
    public let id: String
    public let fileHash: String
    public let location: EPUBLocation
    public let quote: String
    public let createdAt: Date
    public var color: Color
    public var comment: String

    public init?(fileHash: String, path: String, block: Int, chapter: EPUBChapter, selection: NSRange, color: Color = .yellow) {
        guard !fileHash.isEmpty, !path.isEmpty, chapter.blocks.indices.contains(block) else { return nil }
        let part = chapter.blocks[block]
        guard part.image == nil, selection.location >= 0, selection.location < part.text.utf16.count,
              selection.length > 0, selection.length <= part.text.utf16.count - selection.location,
              let range = Range(selection, in: part.text), NSRange(range, in: part.text) == selection else { return nil }
        let text = String(part.text[range])
        guard text.utf16.count == selection.length, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        self.id = UUID().uuidString.lowercased()
        self.fileHash = fileHash
        self.location = EPUBLocation(path: path, block: block, blockCount: chapter.blocks.count, utf16Offset: selection.location)
        self.quote = text
        self.createdAt = Date()
        self.color = color
        self.comment = ""
    }

    public func range(fileHash: String, path: String, chapter: EPUBChapter) -> NSRange? {
        guard self.fileHash == fileHash, location.path == path, location.blockCount == chapter.blocks.count,
              chapter.blocks.indices.contains(location.block), chapter.blocks[location.block].image == nil else { return nil }
        return location.range(of: quote, in: chapter.blocks[location.block].text)
    }

    fileprivate static func decode(_ value: JSONValue) throws -> EPUBMark {
        try JSONDecoder().decode(Self.self, from: value.encoded())
    }
}

public extension LibraryDocument {
    /// A map keyed by UUID lets both snapshot mergers combine independent edits.
    var epubMarks: [EPUBMark] {
        guard kind == .epub, let records = (try? JSONValue.parse(metadataJSON))?.object?["epubMarks"]?.object else { return [] }
        return records.compactMap { key, value -> EPUBMark? in
            guard let mark = try? EPUBMark.decode(value), mark.id == key else { return nil }
            return mark
        }.sorted { $0.createdAt < $1.createdAt }
    }
}

public extension DocumentStore {
    /// Read the latest book in the write transaction. Never replace the entire
    /// collection with a reader's potentially stale copy.
    func changeEPUBMark(id: String, blobID: String, from previous: EPUBMark?, to proposed: EPUBMark?) throws {
        guard let mark = proposed ?? previous else { throw CatalogError.invalidMetadata }
        try db.write { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM working_documents WHERE id=? AND state='active'", arguments: [id]) else {
                throw CatalogError.notFound
            }
            var doc = mapDoc(row)
            guard doc.kind == .epub, doc.originalBlobID == blobID else { throw TransferError.hashMismatch }
            guard var metadata = try JSONValue.parse(doc.metadataJSON).object,
                  metadata["epubMarks"] == nil || metadata["epubMarks"]?.object != nil else { throw CatalogError.invalidMetadata }
            var records = metadata["epubMarks"]?.object ?? [:]
            let stored = try records[mark.id].map(EPUBMark.decode)
            guard stored == previous else { throw CatalogError.concurrentMetadata(fields: ["这条批注"]) }
            if var proposed {
                guard doc.catalog.originalFileHash.map({ $0 == proposed.fileHash }) ?? true else { throw TransferError.hashMismatch }
                if let previous {
                    guard previous.location == proposed.location, previous.fileHash == proposed.fileHash,
                          previous.quote == proposed.quote, previous.createdAt == proposed.createdAt else { throw CatalogError.invalidMetadata }
                }
                proposed.comment = proposed.comment.trimmingCharacters(in: .whitespacesAndNewlines)
                if proposed == previous { return }
                let fields = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(proposed))
                guard let known = fields.object else { throw CatalogError.invalidMetadata }
                let original = records[mark.id]?.object ?? [:]
                records[mark.id] = .object(original.merging(known) { _, new in new })
            } else {
                records.removeValue(forKey: mark.id)
            }
            // Retain the empty map so deleting the last mark and adding a
            // different one on another device merge as two independent changes.
            metadata["epubMarks"] = .object(records)
            doc.metadataJSON = try JSONValue.object(metadata).jsonString()
            _ = try saveDocument(doc, enqueue: true, expectedGeneration: nil, db: db, index: false)
        }
    }
}
