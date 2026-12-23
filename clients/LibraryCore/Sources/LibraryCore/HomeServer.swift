import Foundation
import Security
#if os(macOS)
import SystemConfiguration
#endif

/// Optional build-time policy for a single household. A malformed profile fails
/// closed rather than silently switching back to a saved Internet endpoint.
public struct HomeServer: Sendable {
    public static let bundled = HomeServer(info: Bundle.main.infoDictionary ?? [:])
    public let address: String
    private let host: String
    let transportOrigin: URL?
    private let anchor: Data
    private let valid: Bool

    public init?(info: [String: Any]) {
        let name = (info["TLHomeHost"] as? String ?? "").lowercased()
        let hex = info["TLHomeCA"] as? String ?? ""
        guard !name.isEmpty || !hex.isEmpty else { return nil }
        host = name
        address = "https://\(name):8443"
        // Keep the LAN origin as the workspace and keychain identity. Only
        // requests made on the server Mac use its dedicated loopback port.
        #if os(macOS)
        let localName = SCDynamicStoreCopyLocalHostName(nil) as String?
        let onServer = localName.map { $0.lowercased() + ".local" == name } ?? false
        transportOrigin = URL(string: onServer ? "https://127.0.0.1:18443" : address)
        #else
        transportOrigin = URL(string: address)
        #endif
        var data = Data()
        var digits = hex[...]
        while let byte = UInt8(digits.prefix(2), radix: 16), digits.prefix(2).count == 2 {
            data.append(byte)
            digits = digits.dropFirst(2)
        }
        anchor = digits.isEmpty ? data : Data()
        valid = name.hasSuffix(".local") && SecCertificateCreateWithData(nil, anchor as CFData) != nil
    }

    public func permits(_ url: URL) -> Bool {
        valid && url.host == host && url.absoluteString == address
    }

    func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.allowsCellularAccess = false
        config.urlCredentialStorage = nil
        config.httpShouldSetCookies = false
        config.connectionProxyDictionary = [:]
        config.urlCache = nil
        return URLSession(configuration: config, delegate: HomeTrust(origin: transportOrigin, anchor: anchor), delegateQueue: nil)
    }

    static let transport = bundled?.makeSession()

    #if os(macOS)
    // Bind the saved password to this server Mac and this specific home CA.
    var localAccountService: String? {
        guard valid, transportOrigin?.host == "127.0.0.1" else { return nil }
        return "app.tokenlibrary.home." + BlobIntegrity.sha256(Data(address.utf8) + anchor)
    }
    #endif
}

private final class HomeTrust: NSObject, URLSessionTaskDelegate {
    let origin: URL?
    let anchor: Data

    init(origin: URL?, anchor: Data) {
        self.origin = origin
        self.anchor = anchor
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              space.host.lowercased() == origin?.host, space.port == origin?.port,
              let trust = space.serverTrust, let ca = SecCertificateCreateWithData(nil, anchor as CFData),
              SecTrustSetAnchorCertificates(trust, [ca] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil) else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    // Never forward a session or a login request to a different origin.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
