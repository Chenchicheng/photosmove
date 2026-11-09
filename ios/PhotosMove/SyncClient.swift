import Foundation
import Network
import Security

struct SyncAction: Decodable {
    var kind: String
    var pairId: String
    var newPairId: String?
    var reboundFrom: String?
    var localKey: String?
    var reason: String
}

struct SyncResource: Codable {
    var role: String
    var sha256: String
    var size: Int64
    var filename: String
}

struct SyncRecord: Codable {
    var pairId: String
    var present: Bool
    var localGeneration: Int64
    var remoteAckedLocalGeneration: Int64
    var appliedRemoteGeneration: Int64
    var resources: [SyncResource]
    var albumTitles: [String]
    var favorite: Bool
    var creationDate: Int64
    var localKey: String
    var unackedContent: Bool
    var unackedDelete: Bool
    var deletedHashes: [String]
}

enum SyncError: Error {
    case code(String)
    case badResponse
}

final class SyncClient: NSObject, ObservableObject, NetServiceBrowserDelegate, NetServiceDelegate {
    @Published var discoveredHost: String?
    private let browser = NetServiceBrowser()
    private var resolving: NetService?
    private let session = URLSession(configuration: .ephemeral)
    private let chunkSize = 4 * 1024 * 1024

    override init() {
        super.init()
        browser.delegate = self
    }

    func startDiscovery() {
        browser.searchForServices(ofType: "_photosmove-sync._tcp.", inDomain: "local.")
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        resolving = service
        service.delegate = self
        service.resolve(withTimeout: 5)
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        guard let data = sender.addresses?.first else { return }
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        data.withUnsafeBytes { raw in
            let addr = raw.bindMemory(to: sockaddr.self).baseAddress
            getnameinfo(addr, socklen_t(data.count), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
        }
        let text = String(cString: host)
        if !text.isEmpty {
            DispatchQueue.main.async { self.discoveredHost = text }
        }
    }

    func pair(host: String, pin: String) async throws -> String {
        let body: [String: Any] = ["protocol": 1, "pin": pin]
        let data = try await request(host: host, path: "/v1/pair", method: "POST", token: nil, json: body)
        let obj = try JSONDecoder().decode([String: String].self, from: data)
        guard let token = obj["token"], token.count == 64 else { throw SyncError.badResponse }
        try Keychain.save(token)
        return token
    }

    func exchange(host: String, records: [SyncRecord]) async throws -> (actions: [SyncAction], records: [SyncRecord]) {
        let token = try Keychain.load()
        let payload = IndexBody(protocol: 1, records: records)
        let data = try await request(host: host, path: "/v1/index", method: "POST", token: token, encodable: payload)
        let decoded = try JSONDecoder().decode(IndexResponse.self, from: data)
        return (decoded.actions, decoded.records)
    }

    func deleteDesktop(host: String, pairId: String) async throws {
        let token = try Keychain.load()
        _ = try await request(host: host, path: "/v1/delete", method: "POST", token: token, json: ["pairId": pairId])
    }

    func upload(host: String, pairId: String, albums: [String], resources: [(role: String, url: URL, sha256: String, filename: String)]) async throws -> Int64 {
        let token = try Keychain.load()
        let listed = resources.map { ["role": $0.role, "filename": $0.filename, "sha256": $0.sha256, "size": fileSize($0.url)] as [String: Any] }
        _ = try await request(host: host, path: "/v1/reserve", method: "POST", token: token, json: [
            "pairId": pairId, "albumTitles": albums, "resources": listed
        ])
        var total: Int64 = 0
        for resource in resources {
            total += Int64(fileSize(resource.url))
            try await putChunks(host: host, token: token, pairId: pairId, role: resource.role, url: resource.url)
        }
        return total
    }

    func download(host: String, pairId: String, role: String, to url: URL) async throws -> Int64 {
        let token = try Keychain.load()
        var request = URLRequest(url: endpoint(host, "/v1/blobs/\(pairId)/\(role)"))
        request.httpMethod = "GET"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (temp, response) = try await session.download(for: request)
        try check(response, data: Data())
        _ = try? FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: temp, to: url)
        return Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }

    func metadata(host: String, pairId: String, albums: [String], favorite: Bool, creationDate: Int64) async throws {
        let token = try Keychain.load()
        _ = try await request(host: host, path: "/v1/metadata", method: "POST", token: token, json: [
            "pairId": pairId, "albumTitles": albums, "favorite": favorite, "creationDate": creationDate
        ])
    }

    func ack(host: String, pairId: String) async throws {
        let token = try Keychain.load()
        _ = try await request(host: host, path: "/v1/ack", method: "POST", token: token, json: ["pairId": pairId])
    }

    private func putChunks(host: String, token: String, pairId: String, role: String, url: URL) async throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var offset = 0
        while true {
            let data = try handle.read(upToCount: chunkSize) ?? Data()
            if data.isEmpty { break }
            var request = URLRequest(url: endpoint(host, "/v1/blobs/\(pairId)/\(role)"))
            request.httpMethod = "PUT"
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue(String(offset), forHTTPHeaderField: "X-Offset")
            request.httpBody = data
            let (respData, response) = try await session.data(for: request)
            try check(response, data: respData)
            offset += data.count
        }
    }

    private func request(host: String, path: String, method: String, token: String?, json: [String: Any]) async throws -> Data {
        var request = URLRequest(url: endpoint(host, path))
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        request.httpBody = try JSONSerialization.data(withJSONObject: json)
        let (data, response) = try await session.data(for: request)
        try check(response, data: data)
        return data
    }

    private func request(host: String, path: String, method: String, token: String?, encodable: IndexBody) async throws -> Data {
        var request = URLRequest(url: endpoint(host, path))
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        request.httpBody = try JSONEncoder().encode(encodable)
        let (data, response) = try await session.data(for: request)
        try check(response, data: data)
        return data
    }

    private func check(_ response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else { throw SyncError.badResponse }
        if http.statusCode >= 400 {
            if let obj = try? JSONDecoder().decode([String: String].self, from: data), let code = obj["code"] {
                throw SyncError.code(code)
            }
            throw SyncError.code("E_HTTP_\(http.statusCode)")
        }
    }

    private func endpoint(_ host: String, _ path: String) -> URL {
        URL(string: "http://\(host):53621\(path)")!
    }

    private func fileSize(_ url: URL) -> Int {
        Int((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }
}

private struct IndexBody: Encodable {
    var `protocol`: Int
    var records: [SyncRecord]
}

private struct IndexResponse: Decodable {
    var actions: [SyncAction]
    var records: [SyncRecord]
}

enum Keychain {
    static func save(_ token: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "photosmove.sync",
            kSecAttrAccount as String: "device-token"
        ]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = Data(token.utf8)
        guard SecItemAdd(add as CFDictionary, nil) == errSecSuccess else { throw SyncError.badResponse }
    }

    static func load() throws -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "photosmove.sync",
            kSecAttrAccount as String: "device-token",
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data, let token = String(data: data, encoding: .utf8) else {
            throw SyncError.code("E_AUTH")
        }
        return token
    }
}
