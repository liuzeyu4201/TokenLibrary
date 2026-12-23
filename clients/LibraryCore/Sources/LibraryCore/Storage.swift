import Foundation

/// Portable identity of one immutable original. Local cache paths are kept in LibraryAsset.
public struct BlobDescriptor: Codable, Equatable, Sendable {
    public let version: Int
    public let libraryId: UUID
    public let blobId: UUID
    public let sha256: String
    public let size: Int64
    public let mime: String

    public var objectKey: String {
        let id = blobId.uuidString.lowercased()
        return "v1/libraries/\(libraryId.uuidString.lowercased())/files/\(id.prefix(2))/\(id)"
    }

    static func response(_ encoded: String, library: String?, blob: String, hash: String) throws -> Self {
        guard let data = Data(base64Encoded: encoded),
              let ref = try? JSONDecoder().decode(Self.self, from: data),
              ref.version == 1, ref.blobId == UUID(uuidString: blob),
              library == nil || ref.libraryId == library.flatMap(UUID.init(uuidString:)),
              ref.sha256 == hash, ref.size >= 0, !ref.mime.isEmpty else {
            throw SyncFailure.invalidResponse
        }
        return ref
    }
}

public enum MediaPolicy: Sendable {
    case onDemand, full

    static func preferred(mobile: Bool, hostsLibrary: Bool) -> Self {
        mobile || hostsLibrary ? .onDemand : .full
    }

    static func current(server: URL) -> Self {
        #if os(iOS)
        return preferred(mobile: true, hostsLibrary: false)
        #else
        let home = HomeServer.bundled
        return preferred(mobile: false, hostsLibrary: home?.permits(server) == true &&
                         home?.transportOrigin?.host == "127.0.0.1")
        #endif
    }
}
