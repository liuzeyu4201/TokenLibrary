import Foundation
import XCTest
@testable import LibraryCore

private final class ExternalStubURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class ExternalSourcesTests: XCTestCase, @unchecked Sendable {
    private func makeClient(_ handler: @escaping (URLRequest) throws -> (HTTPURLResponse, Data)) -> SyncClient {
        ExternalStubURLProtocol.handler = handler
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [ExternalStubURLProtocol.self]
        let client = SyncClient(baseURL: URL(string: "http://127.0.0.1:8080")!, session: URLSession(configuration: cfg))
        client.sessionToken = "test-token"
        client.epoch = "11111111-1111-1111-1111-111111111111"
        return client
    }

    private func http(_ url: URL, status: Int = 200, contentType: String = "application/json", body: String) -> (HTTPURLResponse, Data) {
        let resp = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": contentType])!
        return (resp, Data(body.utf8))
    }

    func testListSourcesSearchAndEnqueueDownload() async throws {
        var seenPaths: [String] = []
        var seenIdemKey: String?
        let client = makeClient { req in
            let url = req.url!
            seenPaths.append("\(req.httpMethod ?? "GET") \(url.path)\(url.query.map { "?\($0)" } ?? "")")
            if url.path == "/api/v1/sources" && req.httpMethod == "GET" {
                return self.http(url, body: #"""
                {"data":{
                  "items":[{
                    "id":"src-arxiv","kind":"arxiv","name":"arXiv","baseUrl":"https://export.arxiv.org/api/query",
                    "enabled":true,"builtin":true,"authType":"none","hasCredentials":false,
                    "options":{"allowHttp":false,"defaultCategory":"paper","preferredFormat":"pdf"},
                    "supportsBrowse":true,"supportsSearch":true,"formats":["pdf"],
                    "createdAt":"2026-12-26T02:00:00.123456Z","updatedAt":"2026-12-26T02:00:00Z"
                  }],
                  "maxDownloadBytes":50000000,"secretKeyConfigured":true
                }}
                """#)
            }
            if url.path == "/api/v1/sources/src-arxiv/search" {
                return self.http(url, body: #"""
                {"data":{
                  "sourceId":"src-arxiv","sourceName":"arXiv","title":"arXiv 搜索",
                  "entries":[{
                    "externalId":"1706.03762","title":"Attention Is All You Need",
                    "authors":["Ashish Vaswani"],"year":2017,"doi":"10.48550/arXiv.1706.03762",
                    "abstract":"Transformer paper","tags":["cs.CL"],"category":"paper",
                    "acquisitions":[{
                      "format":"pdf","mime":"application/pdf","fileSize":2215244,
                      "filename":"Attention Is All You Need.pdf","acquisitionToken":"tok-pdf-1"
                    }]
                  }],
                  "navigation":[],"nextToken":"next-tok-1","totalResults":100
                }}
                """#)
            }
            if url.path == "/api/v1/external-downloads" && req.httpMethod == "POST" {
                seenIdemKey = req.value(forHTTPHeaderField: "Idempotency-Key")
                return self.http(url, status: 202, body: #"""
                {"data":{
                  "id":"job-1","sourceId":"src-arxiv","sourceKind":"arxiv","sourceName":"arXiv",
                  "externalId":"1706.03762","format":"pdf","filename":"Attention Is All You Need.pdf",
                  "targetParentId":"root-uuid","putInInbox":true,
                  "metadata":{"title":"Attention Is All You Need","authors":["Ashish Vaswani"],"year":2017},
                  "state":"downloading","bytesDownloaded":1000000,"totalBytes":2000000,"retryable":false,
                  "createdAt":"2026-12-26T02:10:00.500Z","updatedAt":"2026-12-26T02:10:01Z"
                }}
                """#)
            }
            XCTFail("Unexpected request: \(url)")
            return self.http(url, status: 404, body: "{}")
        }

        let list = try await client.listExternalSources()
        XCTAssertEqual(list.items.count, 1)
        XCTAssertEqual(list.items[0].sourceKind, .arxiv)
        XCTAssertNotNil(list.items[0].createdAt)
        XCTAssertTrue(list.secretKeyConfigured)

        let page = try await client.searchExternalSource(id: "src-arxiv", query: "transformer", format: .pdf)
        XCTAssertEqual(page.entries.count, 1)
        XCTAssertEqual(page.entries[0].acquisitions.first?.formatLabel, "PDF")
        XCTAssertEqual(page.nextToken, "next-tok-1")

        let job = try await client.enqueueExternalDownload(
            ExternalEnqueueRequest(acquisitionToken: "tok-pdf-1", putInInbox: true),
            idempotencyKey: "idem-123"
        )
        XCTAssertEqual(seenIdemKey, "idem-123")
        XCTAssertEqual(job.state, .downloading)
        XCTAssertEqual(job.progressFraction ?? 0, 0.5, accuracy: 0.001)
        XCTAssertTrue(seenPaths.contains("GET /api/v1/sources/src-arxiv/search?format=pdf&q=transformer"))
    }

    func testServerErrorMessageIsPreserved() async {
        let client = makeClient { req in
            self.http(req.url!, status: 422, body: #"{"error":{"code":"SSRF_BLOCKED","message":"目标地址属于受限内网或回环地址，已被安全策略拦截","retryable":false}}"#)
        }
        do {
            _ = try await client.createExternalSource(ExternalSourceCreateRequest(name: "Bad", baseUrl: "http://127.0.0.1/opds"))
            XCTFail("Expected SSRF_BLOCKED error")
        } catch let err as ExternalSourceError {
            XCTAssertEqual(err.code, "SSRF_BLOCKED")
            XCTAssertEqual(err.statusCode, 422)
            XCTAssertFalse(err.retryable)
            XCTAssertTrue(err.message.contains("受限内网"))
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }
    }
}
