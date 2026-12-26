import Foundation

// MARK: - Error

public struct ExternalSourceError: LocalizedError, Sendable, Equatable {
    public let statusCode: Int?
    public let code: String
    public let message: String
    public let retryable: Bool

    public init(statusCode: Int? = nil, code: String, message: String, retryable: Bool = false) {
        self.statusCode = statusCode
        self.code = code
        self.message = message
        self.retryable = retryable
    }

    public var errorDescription: String? { message }

    public static func from(_ error: Error) -> ExternalSourceError {
        if let e = error as? ExternalSourceError { return e }
        let failure = SyncFailure.from(error)
        return ExternalSourceError(
            statusCode: failure.statusCode,
            code: failure.serverCode ?? String(describing: failure.kind),
            message: failure.message,
            retryable: failure.isRetryable
        )
    }
}

// MARK: - Models

public enum ExternalSourceKind: String, Codable, Sendable, CaseIterable {
    case opds
    case arxiv

    public var displayName: String {
        switch self {
        case .opds: return "OPDS 书源"
        case .arxiv: return "arXiv"
        }
    }
}

public enum ExternalAuthType: String, Codable, Sendable, CaseIterable {
    case none
    case basic
    case bearer

    public var displayName: String {
        switch self {
        case .none: return "无需认证"
        case .basic: return "用户名密码 (Basic)"
        case .bearer: return "访问令牌 (Bearer)"
        }
    }
}

public enum ExternalBookFormat: String, Codable, Sendable, CaseIterable {
    case all
    case pdf
    case epub

    public var displayName: String {
        switch self {
        case .all: return "全部"
        case .pdf: return "PDF"
        case .epub: return "EPUB"
        }
    }
}

public struct ExternalSourceOptions: Codable, Sendable, Equatable {
    public var allowHttp: Bool
    public var defaultCategory: String
    public var preferredFormat: String
    public var searchUrl: String

    public init(allowHttp: Bool = false, defaultCategory: String = "book", preferredFormat: String = "", searchUrl: String = "") {
        self.allowHttp = allowHttp
        self.defaultCategory = defaultCategory
        self.preferredFormat = preferredFormat
        self.searchUrl = searchUrl
    }

    private enum CodingKeys: String, CodingKey {
        case allowHttp, defaultCategory, preferredFormat, searchUrl
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        allowHttp = (try? c.decode(Bool.self, forKey: .allowHttp)) ?? false
        defaultCategory = (try? c.decode(String.self, forKey: .defaultCategory)) ?? "book"
        preferredFormat = (try? c.decode(String.self, forKey: .preferredFormat)) ?? ""
        searchUrl = (try? c.decode(String.self, forKey: .searchUrl)) ?? ""
    }
}

public struct ExternalSourceCredentials: Codable, Sendable, Equatable {
    public var username: String?
    public var password: String?
    public var token: String?

    public init(username: String? = nil, password: String? = nil, token: String? = nil) {
        self.username = username
        self.password = password
        self.token = token
    }
}

public struct ExternalSource: Codable, Sendable, Identifiable, Equatable, Hashable {
    public let id: String
    public let kind: String
    public let name: String
    public let baseUrl: String
    public let enabled: Bool
    public let builtin: Bool
    public let authType: String
    public let hasCredentials: Bool
    public let options: ExternalSourceOptions
    public let supportsBrowse: Bool
    public let supportsSearch: Bool
    public let formats: [String]
    public let createdAt: Date?
    public let updatedAt: Date?

    public var sourceKind: ExternalSourceKind { ExternalSourceKind(rawValue: kind) ?? .opds }
    public var parsedAuthType: ExternalAuthType { ExternalAuthType(rawValue: authType) ?? .none }

    public func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

public struct ExternalSourceList: Codable, Sendable, Equatable {
    public let items: [ExternalSource]
    public let maxDownloadBytes: Int64
    public let secretKeyConfigured: Bool
}

public struct ExternalSourceCreateRequest: Encodable, Sendable {
    public var kind: String = "opds"
    public var name: String
    public var baseUrl: String
    public var authType: String
    public var credentials: ExternalSourceCredentials?
    public var options: ExternalSourceOptions

    public init(name: String, baseUrl: String, authType: ExternalAuthType = .none,
                credentials: ExternalSourceCredentials? = nil, options: ExternalSourceOptions = ExternalSourceOptions()) {
        self.name = name
        self.baseUrl = baseUrl
        self.authType = authType.rawValue
        self.credentials = credentials
        self.options = options
    }
}

public struct ExternalSourceUpdateRequest: Encodable, Sendable {
    public var name: String?
    public var baseUrl: String?
    public var enabled: Bool?
    public var authType: String?
    public var credentials: ExternalSourceCredentials?
    public var options: ExternalSourceOptions?

    public init(name: String? = nil, baseUrl: String? = nil, enabled: Bool? = nil,
                authType: ExternalAuthType? = nil, credentials: ExternalSourceCredentials? = nil,
                options: ExternalSourceOptions? = nil) {
        self.name = name
        self.baseUrl = baseUrl
        self.enabled = enabled
        self.authType = authType?.rawValue
        self.credentials = credentials
        self.options = options
    }
}

public struct ExternalSourceTestResult: Codable, Sendable, Equatable {
    public let ok: Bool
    public let protocolName: String
    public let feedTitle: String
    public let supportsSearch: Bool
    public let entryCount: Int
    public let navCount: Int
    public let latencyMs: Int64
    public let message: String

    private enum CodingKeys: String, CodingKey {
        case ok
        case protocolName = "protocol"
        case feedTitle, supportsSearch, entryCount, navCount, latencyMs, message
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = (try? c.decode(Bool.self, forKey: .ok)) ?? false
        protocolName = (try? c.decode(String.self, forKey: .protocolName)) ?? ""
        feedTitle = (try? c.decode(String.self, forKey: .feedTitle)) ?? ""
        supportsSearch = (try? c.decode(Bool.self, forKey: .supportsSearch)) ?? false
        entryCount = (try? c.decode(Int.self, forKey: .entryCount)) ?? 0
        navCount = (try? c.decode(Int.self, forKey: .navCount)) ?? 0
        latencyMs = (try? c.decode(Int64.self, forKey: .latencyMs)) ?? 0
        message = (try? c.decode(String.self, forKey: .message)) ?? ""
    }
}

public struct ExternalAcquisition: Codable, Sendable, Identifiable, Equatable {
    public let format: String
    public let mime: String
    public let fileSize: Int64?
    public let filename: String
    public let acquisitionToken: String

    public var id: String { acquisitionToken }
    public var formatLabel: String { format.uppercased() }

    public var formattedSize: String? {
        guard let fileSize, fileSize > 0 else { return nil }
        return ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file)
    }
}

public struct ExternalLibraryMatch: Codable, Sendable, Equatable {
    public let objectId: String
    public let title: String
    public let kind: String
}

public struct ExternalBookEntry: Codable, Sendable, Identifiable, Equatable {
    public let externalId: String
    public let title: String
    public let authors: [String]
    public let year: Int?
    public let publisher: String?
    public let isbn: String?
    public let doi: String?
    public let language: String?
    public let abstract: String?
    public let tags: [String]
    public let sourceURL: String?
    public let category: String
    public let publication: String?
    public let coverToken: String?
    public let acquisitions: [ExternalAcquisition]
    public let inLibrary: ExternalLibraryMatch?

    public var id: String { externalId + "|" + (acquisitions.first?.acquisitionToken.prefix(12) ?? "") }

    public var byline: String {
        var parts: [String] = []
        if !authors.isEmpty { parts.append(authors.prefix(3).joined(separator: "、")) }
        if let year { parts.append(String(year)) }
        if let pub = publication ?? publisher, !pub.isEmpty { parts.append(pub) }
        return parts.joined(separator: " · ")
    }
}

public struct ExternalNavLink: Codable, Sendable, Identifiable, Equatable {
    public let title: String
    public let subtitle: String?
    public let browseToken: String
    public let count: Int?

    public var id: String { browseToken }
}

public struct ExternalCatalogPage: Codable, Sendable, Equatable {
    public let sourceId: String
    public let sourceName: String
    public let title: String
    public let entries: [ExternalBookEntry]
    public let navigation: [ExternalNavLink]
    public let nextToken: String?
    public let prevToken: String?
    public let totalResults: Int?
}

public struct ExternalBookMetadata: Codable, Sendable, Equatable {
    public let title: String?
    public let authors: [String]?
    public let year: Int?
    public let publisher: String?
    public let isbn: String?
    public let doi: String?
    public let language: String?
    public let sourceURL: String?
    public let abstract: String?
    public let tags: [String]?
    public let category: String?
    public let publication: String?
}

public enum ExternalDownloadState: String, Codable, Sendable, Equatable {
    case queued
    case downloading
    case validating
    case importing
    case completed
    case failed
    case cancelled

    public var isActive: Bool {
        switch self {
        case .queued, .downloading, .validating, .importing: return true
        case .completed, .failed, .cancelled: return false
        }
    }

    public var label: String {
        switch self {
        case .queued: return "排队中"
        case .downloading: return "正在下载"
        case .validating: return "正在校验"
        case .importing: return "正在入库"
        case .completed: return "已入库"
        case .failed: return "拉取失败"
        case .cancelled: return "已取消"
        }
    }
}

public struct ExternalDownloadJob: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let sourceId: String?
    public let sourceKind: String
    public let sourceName: String
    public let externalId: String
    public let format: String
    public let filename: String
    public let targetParentId: String
    public let putInInbox: Bool
    public let metadata: ExternalBookMetadata
    public let state: ExternalDownloadState
    public let bytesDownloaded: Int64
    public let totalBytes: Int64?
    public let sha256: String?
    public let blobId: String?
    public let objectId: String?
    public let errorCode: String?
    public let errorMessage: String?
    public let retryable: Bool
    public let createdAt: Date?
    public let updatedAt: Date?
    public let completedAt: Date?

    public var displayTitle: String {
        if let t = metadata.title?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty { return t }
        return filename
    }

    public var progressFraction: Double? {
        guard let totalBytes, totalBytes > 0 else { return nil }
        return min(1, max(0, Double(bytesDownloaded) / Double(totalBytes)))
    }

    public var progressSummary: String {
        let dl = ByteCountFormatter.string(fromByteCount: max(0, bytesDownloaded), countStyle: .file)
        if let totalBytes, totalBytes > 0 {
            let total = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
            return "\(dl) / \(total)"
        }
        return bytesDownloaded > 0 ? dl : state.label
    }
}

public struct ExternalDownloadList: Codable, Sendable, Equatable {
    public let items: [ExternalDownloadJob]
    public let activeCount: Int
}

public struct ExternalEnqueueRequest: Encodable, Sendable {
    public var acquisitionToken: String
    public var targetParentId: String?
    public var putInInbox: Bool
    public var title: String?
    public var filename: String?

    public init(acquisitionToken: String, targetParentId: String? = nil, putInInbox: Bool = true,
                title: String? = nil, filename: String? = nil) {
        self.acquisitionToken = acquisitionToken
        self.targetParentId = targetParentId
        self.putInInbox = putInInbox
        self.title = title
        self.filename = filename
    }
}

// MARK: - Decoding

enum ExternalJSON {
    static func decoder() -> JSONDecoder {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .custom { decoder in
            let c = try decoder.singleValueContainer()
            let raw = try c.decode(String.self)
            let frac = ISO8601DateFormatter()
            frac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let d = frac.date(from: raw) { return d }
            let basic = ISO8601DateFormatter()
            basic.formatOptions = [.withInternetDateTime]
            if let d = basic.date(from: raw) { return d }
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "Invalid ISO-8601 date: \(raw)")
        }
        return dec
    }

    static func encoder() -> JSONEncoder {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        return enc
    }
}

private struct DataEnvelope<T: Decodable>: Decodable {
    let data: T
}

private struct ErrorEnvelope: Decodable {
    struct Body: Decodable {
        let code: String?
        let message: String?
        let retryable: Bool?
    }
    let error: Body?
}

// MARK: - SyncClient External Source API

public extension SyncClient {
    func listExternalSources() async throws -> ExternalSourceList {
        try await extRequest(path: "/api/v1/sources", method: "GET")
    }

    func createExternalSource(_ body: ExternalSourceCreateRequest) async throws -> ExternalSource {
        try await extRequest(path: "/api/v1/sources", method: "POST", body: body)
    }

    func updateExternalSource(id: String, _ body: ExternalSourceUpdateRequest) async throws -> ExternalSource {
        try await extRequest(path: "/api/v1/sources/\(id)", method: "PATCH", body: body)
    }

    func deleteExternalSource(id: String) async throws {
        struct Deleted: Decodable { let deleted: Bool }
        let _: Deleted = try await extRequest(path: "/api/v1/sources/\(id)", method: "DELETE")
    }

    func testExternalSource(id: String) async throws -> ExternalSourceTestResult {
        try await extRequest(path: "/api/v1/sources/\(id)/test", method: "POST", timeout: 45)
    }

    func searchExternalSource(id: String, query: String, format: ExternalBookFormat = .all,
                              pageToken: String? = nil) async throws -> ExternalCatalogPage {
        var q: [String: String] = ["q": query, "format": format.rawValue]
        if let pageToken, !pageToken.isEmpty { q["pageToken"] = pageToken }
        return try await extRequest(path: "/api/v1/sources/\(id)/search", method: "GET", query: q, timeout: 45)
    }

    func browseExternalSource(id: String, browseToken: String? = nil,
                              format: ExternalBookFormat = .all) async throws -> ExternalCatalogPage {
        var q: [String: String] = ["format": format.rawValue]
        if let browseToken, !browseToken.isEmpty { q["browseToken"] = browseToken }
        return try await extRequest(path: "/api/v1/sources/\(id)/browse", method: "GET", query: q, timeout: 45)
    }

    func fetchExternalCover(sourceId: String, coverToken: String) async throws -> Data {
        var req = try request(path: "/api/v1/sources/\(sourceId)/cover", method: "GET", auth: true)
        req.setValue("image/*", forHTTPHeaderField: "Accept")
        req.timeoutInterval = 20
        guard var parts = URLComponents(url: req.url!, resolvingAgainstBaseURL: false) else {
            throw ExternalSourceError(code: "INVALID_ADDRESS", message: "无效的服务器地址")
        }
        parts.queryItems = [URLQueryItem(name: "coverToken", value: coverToken)]
        req.url = parts.url
        let (data, _) = try await extPerform(req)
        return data
    }

    func enqueueExternalDownload(_ body: ExternalEnqueueRequest,
                                 idempotencyKey: String = UUID().uuidString.lowercased()) async throws -> ExternalDownloadJob {
        try await extRequest(path: "/api/v1/external-downloads", method: "POST",
                             headers: ["Idempotency-Key": idempotencyKey], body: body)
    }

    func listExternalDownloads(activeOnly: Bool = false, limit: Int = 30, offset: Int = 0) async throws -> ExternalDownloadList {
        try await extRequest(path: "/api/v1/external-downloads", method: "GET", query: [
            "scope": activeOnly ? "active" : "all",
            "limit": String(limit),
            "offset": String(offset),
        ])
    }

    func getExternalDownload(id: String) async throws -> ExternalDownloadJob {
        try await extRequest(path: "/api/v1/external-downloads/\(id)", method: "GET")
    }

    func cancelExternalDownload(id: String) async throws -> ExternalDownloadJob {
        try await extRequest(path: "/api/v1/external-downloads/\(id)/cancel", method: "POST")
    }

    func retryExternalDownload(id: String) async throws -> ExternalDownloadJob {
        try await extRequest(path: "/api/v1/external-downloads/\(id)/retry", method: "POST")
    }

    func deleteExternalDownload(id: String) async throws {
        struct Deleted: Decodable { let deleted: Bool }
        let _: Deleted = try await extRequest(path: "/api/v1/external-downloads/\(id)", method: "DELETE")
    }

    private func extRequest<T: Decodable>(
        path: String,
        method: String,
        query: [String: String] = [:],
        headers: [String: String] = [:],
        timeout: TimeInterval? = nil
    ) async throws -> T {
        var req = try request(path: path, method: method, auth: true)
        if let timeout { req.timeoutInterval = timeout }
        if !query.isEmpty {
            guard var parts = URLComponents(url: req.url!, resolvingAgainstBaseURL: false) else {
                throw ExternalSourceError(code: "INVALID_ADDRESS", message: "无效的服务器地址")
            }
            parts.queryItems = query.keys.sorted().map { URLQueryItem(name: $0, value: query[$0]) }
            req.url = parts.url
        }
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let (data, _) = try await extPerform(req)
        do {
            return try ExternalJSON.decoder().decode(DataEnvelope<T>.self, from: data).data
        } catch {
            throw ExternalSourceError(code: "INVALID_RESPONSE", message: "无法解析服务器返回的外置书源数据")
        }
    }

    private func extRequest<Body: Encodable, T: Decodable>(
        path: String,
        method: String,
        query: [String: String] = [:],
        headers: [String: String] = [:],
        body: Body,
        timeout: TimeInterval? = nil
    ) async throws -> T {
        var req = try request(path: path, method: method, auth: true)
        if let timeout { req.timeoutInterval = timeout }
        if !query.isEmpty {
            guard var parts = URLComponents(url: req.url!, resolvingAgainstBaseURL: false) else {
                throw ExternalSourceError(code: "INVALID_ADDRESS", message: "无效的服务器地址")
            }
            parts.queryItems = query.keys.sorted().map { URLQueryItem(name: $0, value: query[$0]) }
            req.url = parts.url
        }
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = try ExternalJSON.encoder().encode(body)
        let (data, _) = try await extPerform(req)
        do {
            return try ExternalJSON.decoder().decode(DataEnvelope<T>.self, from: data).data
        } catch {
            throw ExternalSourceError(code: "INVALID_RESPONSE", message: "无法解析服务器返回的外置书源数据")
        }
    }

    private func extPerform(_ req: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            try Task.checkCancellation()
            let (data, resp) = try await session.data(for: req)
            try Task.checkCancellation()
            guard let http = resp as? HTTPURLResponse else {
                throw ExternalSourceError(code: "INVALID_RESPONSE", message: "服务器返回了无效响应")
            }
            guard (200..<300).contains(http.statusCode) else {
                if let env = try? JSONDecoder().decode(ErrorEnvelope.self, from: data), let err = env.error {
                    throw ExternalSourceError(
                        statusCode: http.statusCode,
                        code: err.code ?? "HTTP_\(http.statusCode)",
                        message: err.message ?? SyncFailure.http(code: http.statusCode, serverCode: err.code).message,
                        retryable: err.retryable ?? (http.statusCode >= 500 || http.statusCode == 429)
                    )
                }
                let f = SyncFailure.http(code: http.statusCode)
                throw ExternalSourceError(statusCode: http.statusCode, code: "HTTP_\(http.statusCode)", message: f.message, retryable: f.isRetryable)
            }
            return (data, http)
        } catch let err as ExternalSourceError {
            throw err
        } catch {
            if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                throw CancellationError()
            }
            throw ExternalSourceError.from(error)
        }
    }
}
