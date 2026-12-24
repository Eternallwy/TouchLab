import Foundation
import CryptoKit
import Security
import Darwin

// Private installation credentials never enter the QR, args, defaults or logs.
// A fresh certificate pin in the authenticated create response identifies the
// isolated room. The registration API has a different, pre-enrolled pin.
struct PairingServiceClient: Sendable {
    struct Config: Codable, Sendable {
        let ip: String
        let port: UInt16
        let pin: String
        let token: String
    }

    struct Room: Sendable {
        let id: String
        let command: String
        let invitation: String
        let ttl: Int
    }

    enum Failure: LocalizedError {
        case invalid, storage, unavailable, rejected, busy, expired, limited

        var errorDescription: String? {
            switch self {
            case .invalid: return "请核对配对服务地址、端口、证书指纹与登记凭据。"
            case .storage: return "请解锁钥匙串，并允许触界读取或更新配对设置。"
            case .unavailable: return "未能安全连接配对服务，请检查网络与证书。"
            case .rejected: return "主机登记凭据无效，请重新登记。"
            case .busy: return "服务正在共享，请稍后重试。"
            case .expired: return "本次邀请或连接已过期，请重新配对。"
            case .limited: return "请求过于频繁，请稍后重试。"
            }
        }
    }

    private static var keychain: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "dev.leo.touchlab.pairing.v1",
         kSecAttrAccount as String: "registered-host",
         kSecAttrSynchronizable as String: false]
    }

    static func load() throws -> Config? {
        var query = keychain
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data,
              let config = try? JSONDecoder().decode(Config.self, from: data) else { throw Failure.storage }
        _ = try Self(config)
        return config
    }

    static func save(_ config: Config) throws {
        _ = try Self(config)
        let attrs: [String: Any] = [
            kSecValueData as String: try JSONEncoder().encode(config),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        var status = SecItemUpdate(keychain as CFDictionary, attrs as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(keychain.merging(attrs, uniquingKeysWith: { _, new in new }) as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw Failure.storage }
    }

    static func delete() throws {
        let status = SecItemDelete(keychain as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure.storage }
    }

    private let config: Config

    init(_ config: Config) throws {
        guard Self.allowed(config.ip), Self.portAllowed(config.port),
              Self.hexPin(config.pin), Self.validToken(config.token, size: 43) else { throw Failure.invalid }
        self.config = config
    }

    private static func allowed(_ ip: String) -> Bool {
        var raw = in_addr()
        guard ip.utf8.count <= 15, ip.utf8.allSatisfy({ $0 == 46 || (48...57).contains($0) }),
              inet_pton(AF_INET,ip,&raw) == 1 else { return false }
        #if PAIRING_SERVICE_TEST
        if ip == "127.0.0.1" { return true }
        #endif
        switch UInt32(bigEndian: raw.s_addr) {
        case 0...0x00ffffff, 0x0a000000...0x0affffff, 0x64400000...0x647fffff,
             0x7f000000...0x7fffffff, 0xa9fe0000...0xa9feffff, 0xac100000...0xac1fffff,
             0xc0000000...0xc00000ff, 0xc0000200...0xc00002ff, 0xc0a80000...0xc0a8ffff,
             0xc6120000...0xc613ffff, 0xc6336400...0xc63364ff, 0xcb007100...0xcb0071ff,
             0xe0000000...0xffffffff: return false
        default: return true
        }
    }

    private static func portAllowed(_ port: UInt16) -> Bool { port == 443 || port >= 1024 }

    private static func validToken(_ token: String, size: Int) -> Bool {
        token.utf8.count == size && token.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }
    }

    private static func hexPin(_ pin: String) -> Bool {
        pin.utf8.count == 64 && pin.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private struct Created: Decodable {
        let room: String, ticket: String, pin: String, port: UInt16, key: String, ttl: Int
    }
    private struct Lease: Decodable { let ttl: Int }

    func create() async throws -> Room {
        let response: Created = try await request("create")
        guard Self.validToken(response.room, size: 22), Self.validToken(response.ticket, size: 43),
              Self.hexPin(response.pin), Self.portAllowed(response.port), response.port != config.port,
              (16...192).contains(response.key.utf8.count),
              Self.validToken(response.key, size: response.key.utf8.count),
              (1...120).contains(response.ttl) else { throw Failure.unavailable }
        let command = ["host","wan-auto",String(response.port),config.ip,response.pin,response.key,"udp"]
        let invite = ["TL5",config.ip,String(config.port),config.pin,response.room,response.ticket,""]
        return Room(id: response.room,command: command.joined(separator: " "),
                    invitation: invite.joined(separator: "|"),ttl: response.ttl)
    }

    func activate(_ room: Room) async throws -> Int { try await refresh("activate",room) }
    func renew(_ room: Room) async throws -> Int { try await refresh("renew",room) }

    private func refresh(_ action: String, _ room: Room) async throws -> Int {
        let lease: Lease = try await request(action, room.id)
        guard (1...60).contains(lease.ttl) else { throw Failure.expired }
        return lease.ttl
    }

    func end(_ room: Room) async throws {
        let lease: Lease = try await request("end", room.id)
        guard lease.ttl == 0 else { throw Failure.unavailable }
    }

    private func request<T: Decodable>(_ operation: String, _ room: String? = nil) async throws -> T {
        guard let url = URL(string: "https://\(config.ip):\(config.port)/v1/\(operation)") else {
            throw Failure.invalid
        }
        var msg = URLRequest(url: url)
        msg.httpMethod = "POST"
        msg.setValue("application/json",forHTTPHeaderField: "Content-Type")
        msg.setValue("Bearer "+config.token,forHTTPHeaderField: "Authorization")
        msg.httpBody = try JSONEncoder().encode(room.map { ["room":$0] } ?? [:])
        let options = URLSessionConfiguration.ephemeral
        options.urlCache = nil
        options.httpCookieStorage = nil
        options.urlCredentialStorage = nil
        options.requestCachePolicy = .reloadIgnoringLocalCacheData
        options.connectionProxyDictionary = [:]
        options.tlsMinimumSupportedProtocolVersion = .TLSv12
        options.timeoutIntervalForRequest = 8
        options.timeoutIntervalForResource = operation == "create" ? 20 : 9
        let trust = Trust(config)
        let session = URLSession(configuration: options,delegate: trust,delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        do {
            let (bytes,response) = try await session.bytes(for: msg, delegate: trust)
            guard let http = response as? HTTPURLResponse, http.url == url else { throw Failure.unavailable }
            switch http.statusCode {
            case 200: break
            case 401: throw Failure.rejected
            case 409: throw Failure.busy
            case 410: throw Failure.expired
            case 429: throw Failure.limited
            default: throw Failure.unavailable
            }
            guard response.mimeType == "application/json", response.expectedContentLength <= 2048 else {
                throw Failure.unavailable
            }
            var data = Data()
            for try await byte in bytes {
                guard data.count < 2048 else { throw Failure.unavailable }
                data.append(byte)
            }
            return try JSONDecoder().decode(T.self, from: data)
        } catch let known as Failure { throw known }
        catch { throw Failure.unavailable }
    }

    private final class Trust: NSObject, URLSessionTaskDelegate {
        let ip: String, pin: String
        init(_ config: Config) { ip = config.ip; pin = config.pin }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            urlSession(session,didReceive: challenge,completionHandler: completionHandler)
        }

        func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            let space = challenge.protectionSpace
            let now = Date()
            guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust, space.host == ip,
                  let trust = space.serverTrust,
                  SecTrustSetNetworkFetchAllowed(trust,false) == errSecSuccess,
                  let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first,
                  let start = SecCertificateCopyNotValidBeforeDate(leaf) as Date?, now >= start,
                  let end = SecCertificateCopyNotValidAfterDate(leaf) as Date?, now < end,
                  SHA256.hash(data: SecCertificateCopyData(leaf) as Data)
                    .map({ String(format: "%02x", $0) }).joined() == pin,
                  SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, ip as CFString)) == errSecSuccess,
                  SecTrustSetAnchorCertificates(trust, [leaf] as CFArray) == errSecSuccess,
                  SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
                  SecTrustEvaluateWithError(trust, nil) else {
                completionHandler(.cancelAuthenticationChallenge,nil)
                return
            }
            completionHandler(.useCredential,URLCredential(trust: trust))
        }
    }
}
