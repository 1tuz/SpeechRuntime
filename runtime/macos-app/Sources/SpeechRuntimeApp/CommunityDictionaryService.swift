#if os(macOS)
import AppKit
import Combine
import CryptoKit
import Foundation
import Security
import SpeechTextTools

/// Configuration is public metadata, never a secret. The App must be installed
/// only on the dedicated dictionary repository, with Issues read/write.
private enum CommunityGitHub {
    static let repository = "1tuz/speech-runtime-dictionary"
    static let api = URL(string: "https://api.github.com")!
    static let raw = URL(string: "https://raw.githubusercontent.com/\(repository)/main/")!
    static let verification = URL(string: "https://github.com/login/device")!
    static var clientID: String? {
        let id = (Bundle.main.object(forInfoDictionaryKey: "CommunityGitHubClientID") as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return id.isEmpty ? nil : id
    }
}

private struct CommunityToken: Codable {
    let access: String
    let refresh: String?
    let expiry: Date?
    let owner: Int64
    let login: String
}

private enum CommunityKeychain {
    private static let key: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.speechruntime.app.community-github",
        kSecAttrAccount as String: "device-flow"
    ]
    static func read() throws -> CommunityToken? {
        var query = key
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = value as? Data else { throw CommunityFailure.keychain }
        return try JSONDecoder().decode(CommunityToken.self, from: data)
    }
    static func write(_ token: CommunityToken) throws {
        let data = try JSONEncoder().encode(token)
        let attrs = [kSecValueData as String: data]
        let status = SecItemUpdate(key as CFDictionary, attrs as CFDictionary)
        if status == errSecItemNotFound {
            var query = key
            query[kSecValueData as String] = data
            guard SecItemAdd(query as CFDictionary, nil) == errSecSuccess else { throw CommunityFailure.keychain }
        } else if status != errSecSuccess { throw CommunityFailure.keychain }
    }
    static func remove() throws {
        let status = SecItemDelete(key as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw CommunityFailure.keychain }
    }
}

private enum CommunityFailure: LocalizedError {
    case config, keychain, invalidResponse, unauthorized, rateLimited, rejected, expired, queueFull, browser, rollback
    case http(Int)
    var errorDescription: String? {
        switch self {
        case .config: return L("community.error.configuration")
        case .keychain: return L("community.error.keychain")
        case .invalidResponse: return L("community.error.response")
        case .unauthorized: return L("community.error.authorization")
        case .rateLimited: return L("community.error.rate")
        case .rejected: return L("community.error.rejected")
        case .expired: return L("community.error.expired")
        case .queueFull: return L("community.error.queue")
        case .browser: return L("community.error.browser")
        case .rollback: return L("community.error.rollback")
        case .http(let code): return String(format: L("community.error.http"), code)
        }
    }
}

private struct DeviceGrant: Decodable {
    let device_code: String
    let user_code: String
    let verification_uri: String
    let expires_in: Int
    let interval: Int
}
private struct OAuthReply: Decodable {
    let access_token: String?
    let refresh_token: String?
    let expires_in: Int?
    let error: String?
}
private struct GitHubAccount: Decodable { let id: Int64; let login: String }
private struct GitHubIssue: Decodable {
    struct Author: Decodable { let id: Int64 }
    let title: String
    let user: Author?
}
private struct CommunityManifest: Decodable {
    let version: Int
    let revision: Int
    let sha256: String
}
private struct QueuedCommunityBatch: Codable {
    let owner: Int64
    let submission: CommunitySubmission
    /// A POST can succeed even if its response is lost. Reconcile this ID
    /// against existing issues before sending again; the server also deduplicates.
    var attempted: Bool = false
}

/// Deny redirects before sending any credentials or device codes to another host.
private final class CommunityNoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor
final class CommunityDictionaryService: ObservableObject {
    static let shared = CommunityDictionaryService()
    @Published private(set) var enabled = false
    @Published private(set) var sharing = false
    @Published private(set) var account: String?
    @Published private(set) var entryCount = 0
    @Published private(set) var pendingCount = 0
    @Published private(set) var checkedAt: Date?
    @Published private(set) var deviceCode: String?
    @Published private(set) var connecting = false
    @Published private(set) var syncing = false
    @Published private(set) var message: String?
    var configured: Bool { CommunityGitHub.clientID != nil }

    private var cache = CommunityDictionaryCache()
    private var token: CommunityToken?
    private var queue: [QueuedCommunityBatch] = []
    private var queueReadable = true
    private var authTask: Task<Void, Never>?
    private var syncTask: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var nextRetry = Date.distantPast
    private var failureCount = 0
    private var generation = 0
    private let queueURL = CommunityDictionaryCache.defaultURL.deletingLastPathComponent().appendingPathComponent("community-submissions.json")
    private let defaults = UserDefaults.standard
    private let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 60
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        return URLSession(configuration: configuration, delegate: CommunityNoRedirects(), delegateQueue: nil)
    }()

    private init() {
        do {
            cache = try CommunityDictionaryCache.read()
            enabled = cache.enabled; entryCount = cache.document?.entries.count ?? 0; checkedAt = cache.checkedAt
        } catch { message = L("community.error.response") }
        do { token = try CommunityKeychain.read(); account = token?.login }
        catch { message = L("community.error.keychain") }
        sharing = token != nil && defaults.bool(forKey: "communitySharingEnabled")
        do {
            if FileManager.default.fileExists(atPath: queueURL.path) {
                let size = try queueURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? Int.max
                guard size <= CommunityDictionaryCache.maximumBytes else { throw CommunityFailure.queueFull }
                queue = try JSONDecoder().decode([QueuedCommunityBatch].self, from: Data(contentsOf: queueURL))
                // Re-validate decoded data before any public write.
                for batch in queue {
                    guard batch.submission.schema == 1, (1...25).contains(batch.submission.corrections.count) else { throw CommunityFailure.invalidResponse }
                    for pair in batch.submission.corrections { _ = try CommunityCorrection(source: pair.source, target: pair.target) }
                }
            }
        } catch { queueReadable = false; sharing = false; message = L("community.error.queue") }
        updatePendingCount()
    }

    func start() {
        guard timer == nil else { return }
        synchronize()
        timer = Task { [weak self] in
            while !Task.isCancelled {
                // Retry sooner after failure, otherwise the next scheduled pull/push is hourly.
                do { try await Task.sleep(nanoseconds: 60_000_000_000) } catch { return }
                guard let self else { return }
                if Date() >= self.nextRetry { self.synchronize() }
            }
        }
    }

    func setEnabled(_ value: Bool) {
        var changed = cache; changed.enabled = value
        do { try changed.write(); cache = changed; enabled = value }
        catch { message = L("community.error.response"); return }
        generation += 1
        syncTask?.cancel()
        if value { synchronizeAfterCurrentTask() }
    }

    func setSharing(_ value: Bool) {
        guard !value || (configured && token != nil && queueReadable) else { return }
        sharing = value; defaults.set(value, forKey: "communitySharingEnabled")
        generation += 1; syncTask?.cancel()
        if !value {
            // Withdrawal stops future publication and deletes unsent items. Already
            // public GitHub issues cannot be unpublished by toggling this switch.
            if queueReadable { do { try persistQueue([]) } catch { queueReadable = false; message = L("community.error.queue") } }
        } else { synchronizeAfterCurrentTask() }
    }

    func connect() {
        guard !connecting, !syncing, let clientID = CommunityGitHub.clientID else { return }
        connecting = true; message = nil
        authTask = Task { [weak self] in
            guard let self else { return }
            defer { self.connecting = false; self.deviceCode = nil; self.authTask = nil }
            do {
                let grant: DeviceGrant = try await self.oauth(path: "device/code", fields: ["client_id": clientID])
                guard grant.verification_uri == CommunityGitHub.verification.absoluteString,
                      (1...1800).contains(grant.expires_in), (1...120).contains(grant.interval),
                      !grant.device_code.isEmpty, !grant.user_code.isEmpty else { throw CommunityFailure.invalidResponse }
                try Task.checkCancellation()
                self.deviceCode = grant.user_code
                self.openBrowser()
                let deadline = Date().addingTimeInterval(TimeInterval(grant.expires_in))
                var interval = grant.interval
                while Date() < deadline {
                    try await Task.sleep(nanoseconds: UInt64(interval) * 1_000_000_000)
                    guard Date() < deadline else { break }
                    let reply: OAuthReply = try await self.oauth(path: "oauth/access_token", fields: [
                        "client_id": clientID, "device_code": grant.device_code,
                        "grant_type": "urn:ietf:params:oauth:grant-type:device_code"
                    ])
                    switch reply.error {
                    case "authorization_pending": continue
                    case "slow_down": interval = min(300, interval + 5); continue
                    case "expired_token": throw CommunityFailure.expired
                    case "access_denied": throw CommunityFailure.rejected
                    case nil: break
                    default: throw CommunityFailure.unauthorized
                    }
                    guard let access = reply.access_token, !access.isEmpty else { throw CommunityFailure.invalidResponse }
                    let user: GitHubAccount = try await self.accountInfo(access)
                    try Task.checkCancellation()
                    let new = CommunityToken(access: access, refresh: reply.refresh_token,
                                             expiry: reply.expires_in.map { Date().addingTimeInterval(TimeInterval($0)) },
                                             owner: user.id, login: user.login)
                    // Do not transfer a previous account's pending submissions.
                    if self.queueReadable { try self.persistQueue(self.queue.filter { $0.owner == user.id }) }
                    try CommunityKeychain.write(new)
                    self.token = new; self.account = user.login
                    self.sharing = false; self.defaults.set(false, forKey: "communitySharingEnabled")
                    self.updatePendingCount()
                    return
                }
                throw CommunityFailure.expired
            } catch is CancellationError {} catch { self.message = self.safeMessage(error) }
        }
    }

    func cancelConnection() { authTask?.cancel() }
    func openBrowser() {
        // NSWorkspace respects the user's configured default web browser.
        guard NSWorkspace.shared.open(CommunityGitHub.verification) else { message = L("community.error.browser"); return }
    }
    func copyCode() {
        guard let deviceCode else { return }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(deviceCode, forType: .string)
    }
    func disconnect() {
        generation += 1; authTask?.cancel(); syncTask?.cancel()
        sharing = false; defaults.set(false, forKey: "communitySharingEnabled")
        do { try CommunityKeychain.remove(); token = nil; account = nil }
        catch { message = L("community.error.keychain") }
        if queueReadable { do { try persistQueue([]) } catch { queueReadable = false; message = L("community.error.queue") } }
        updatePendingCount()
    }

    /// Called only following an explicit, per-pair public sharing confirmation.
    /// A local save and its error handling remain independent from GitHub.
    func enqueue(source: String, target: String) throws {
        guard sharing, queueReadable, let token else { return }
        let pair = try CommunityCorrection(source: source, target: target)
        if queue.contains(where: { $0.owner == token.owner && $0.submission.corrections.contains(pair) }) { return }
        guard pendingCount < 250 else { throw CommunityFailure.queueFull }
        var updated = queue
        if let index = updated.lastIndex(where: { $0.owner == token.owner && !$0.attempted && $0.submission.corrections.count < 25 }) {
            let previous = updated[index].submission
            updated[index] = .init(owner: token.owner, submission: try .init(batchID: previous.batchID, corrections: previous.corrections + [pair]))
        } else { updated.append(.init(owner: token.owner, submission: try .init(corrections: [pair]))) }
        try persistQueue(updated)
    }

    private func persistQueue(_ value: [QueuedCommunityBatch]) throws {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(value)
        guard data.count <= CommunityDictionaryCache.maximumBytes else { throw CommunityFailure.queueFull }
        try FileManager.default.createDirectory(at: queueURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: queueURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: queueURL.path)
        queue = value; updatePendingCount()
    }
    private func updatePendingCount() {
        pendingCount = queue.filter { $0.owner == token?.owner }.reduce(0) { $0 + $1.submission.corrections.count }
    }

    func synchronize() {
        guard syncTask == nil, !connecting, enabled || (sharing && token != nil && queueReadable && pendingCount > 0) else { return }
        syncing = true; message = nil
        let current = generation
        syncTask = Task { [weak self] in
            guard let self else { return }
            defer { self.syncing = false; self.syncTask = nil }
            var failure: Error?
            if self.enabled { do { try await self.pull(generation: current) } catch { failure = error } }
            if !Task.isCancelled, self.generation == current, self.sharing, self.pendingCount > 0 {
                do { try await self.push(generation: current) } catch { failure = failure ?? error }
            }
            guard !Task.isCancelled, self.generation == current else { return }
            if let failure {
                self.failureCount = min(self.failureCount + 1, 6)
                self.nextRetry = Date().addingTimeInterval(min(3600, 60 * pow(2, Double(self.failureCount))))
                self.message = self.safeMessage(failure)
            } else {
                self.failureCount = 0; self.nextRetry = Date().addingTimeInterval(3600)
            }
        }
    }
    private func synchronizeAfterCurrentTask() {
        let previous = syncTask
        Task { [weak self] in
            await previous?.value
            self?.synchronize()
        }
    }
    private func ensureCurrent(_ value: Int) throws {
        try Task.checkCancellation()
        guard generation == value else { throw CancellationError() }
    }

    private func pull(generation current: Int) async throws {
        var request = URLRequest(url: CommunityGitHub.raw.appendingPathComponent("manifest.json"))
        if let etag = cache.etag, cache.document != nil { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        let (data, response) = try await requestData(request, allowedHost: "raw.githubusercontent.com")
        var next = cache
        if response.statusCode == 304 {
            guard cache.document != nil else { throw CommunityFailure.invalidResponse }
        } else {
            try requireSuccess(response)
            let manifest = try JSONDecoder().decode(CommunityManifest.self, from: data)
            guard manifest.version == 1, manifest.revision >= 0, manifest.sha256.count == 64,
                  manifest.sha256.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { throw CommunityFailure.invalidResponse }
            let digest = manifest.sha256.lowercased()
            let url = CommunityGitHub.raw.appendingPathComponent("dictionary").appendingPathComponent(digest + ".json")
            let (bytes, result) = try await requestData(URLRequest(url: url), allowedHost: "raw.githubusercontent.com")
            try requireSuccess(result)
            guard SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == digest else { throw CommunityFailure.invalidResponse }
            let document = try JSONDecoder().decode(DictionaryDocument.self, from: bytes)
            try document.validate()
            guard document.revision == manifest.revision else { throw CommunityFailure.invalidResponse }
            guard document.revision >= (cache.document?.revision ?? 0) else { throw CommunityFailure.rollback }
            if let previous = cache.document, previous.revision == document.revision, previous != document {
                throw CommunityFailure.invalidResponse
            }
            next.document = document; next.etag = response.value(forHTTPHeaderField: "ETag")
        }
        try ensureCurrent(current); guard enabled else { throw CancellationError() }
        next.enabled = true; next.checkedAt = Date()
        try next.write(); cache = next; checkedAt = next.checkedAt; entryCount = next.document?.entries.count ?? 0
    }

    private func push(generation current: Int) async throws {
        guard let clientID = CommunityGitHub.clientID, var currentToken = token else { throw CommunityFailure.config }
        if let expiry = currentToken.expiry, expiry.timeIntervalSinceNow < 120 {
            guard let refresh = currentToken.refresh else { throw CommunityFailure.unauthorized }
            let reply: OAuthReply = try await oauth(path: "oauth/access_token", fields: [
                "client_id": clientID, "grant_type": "refresh_token", "refresh_token": refresh
            ])
            guard let access = reply.access_token, let refresh = reply.refresh_token else { throw CommunityFailure.unauthorized }
            try ensureCurrent(current)
            currentToken = CommunityToken(access: access, refresh: refresh, expiry: reply.expires_in.map { Date().addingTimeInterval(TimeInterval($0)) }, owner: currentToken.owner, login: currentToken.login)
            try CommunityKeychain.write(currentToken); token = currentToken
        }
        // Bounded work per tick. The queue stays on disk on every failure.
        for _ in 0..<4 {
            try ensureCurrent(current); guard sharing, token?.owner == currentToken.owner else { return }
            guard let index = queue.firstIndex(where: { $0.owner == currentToken.owner }) else { return }
            let batch = queue[index]
            let found = batch.attempted ? try await issueExists(batch, token: currentToken) : false
            try ensureCurrent(current)
            if !found {
                guard let index = queue.firstIndex(where: { $0.submission.batchID == batch.submission.batchID }) else { return }
                var changed = queue; changed[index].attempted = true; try persistQueue(changed)
                let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
                let body = String(decoding: try encoder.encode(batch.submission), as: UTF8.self)
                let url = CommunityGitHub.api.appendingPathComponent("repos/\(CommunityGitHub.repository)/issues")
                var request = authorized(url, token: currentToken.access)
                request.httpMethod = "POST"; request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = try JSONSerialization.data(withJSONObject: ["title": batch.submission.title, "body": body])
                let (_, response) = try await requestData(request, allowedHost: "api.github.com")
                try requireSuccess(response)
                guard response.statusCode == 201 else { throw CommunityFailure.invalidResponse }
            }
            try ensureCurrent(current)
            try persistQueue(queue.filter { $0.submission.batchID != batch.submission.batchID })
        }
    }

    private func issueExists(_ batch: QueuedCommunityBatch, token: CommunityToken) async throws -> Bool {
        // GitHub search is eventually consistent. List the user's own issues
        // including closed ones; bounded pagination avoids an unbounded scan.
        for page in 1...10 {
            var components = URLComponents(url: CommunityGitHub.api.appendingPathComponent("repos/\(CommunityGitHub.repository)/issues"), resolvingAgainstBaseURL: false)!
            components.queryItems = [URLQueryItem(name: "state", value: "all"), .init(name: "creator", value: token.login), .init(name: "per_page", value: "100"), .init(name: "page", value: String(page))]
            let (data, response) = try await requestData(authorized(components.url!, token: token.access), allowedHost: "api.github.com")
            try requireSuccess(response)
            let issues = try JSONDecoder().decode([GitHubIssue].self, from: data)
            if issues.contains(where: { $0.title == batch.submission.title && $0.user?.id == batch.owner }) { return true }
            if issues.count < 100 { return false }
        }
        // Do not send a possibly duplicate request when the scan is incomplete.
        throw CommunityFailure.rejected
    }

    private func accountInfo(_ access: String) async throws -> GitHubAccount {
        let (data, response) = try await requestData(authorized(CommunityGitHub.api.appendingPathComponent("user"), token: access), allowedHost: "api.github.com")
        try requireSuccess(response)
        return try JSONDecoder().decode(GitHubAccount.self, from: data)
    }
    private func authorized(_ url: URL, token: String) -> URLRequest {
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        return request
    }
    private func oauth<T: Decodable>(path: String, fields: [String: String]) async throws -> T {
        var request = URLRequest(url: URL(string: "https://github.com/login/\(path)")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        request.httpBody = fields.sorted { $0.key < $1.key }.map { key, value in
            "\(key)=\(value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")"
        }.joined(separator: "&").data(using: .utf8)
        let (data, response) = try await requestData(request, allowedHost: "github.com")
        try requireSuccess(response)
        return try JSONDecoder().decode(T.self, from: data)
    }
    private func requestData(_ request: URLRequest, allowedHost: String) async throws -> (Data, HTTPURLResponse) {
        // Stream with a hard memory cap; GitHub endpoints must remain on HTTPS.
        let (bytes, raw) = try await session.bytes(for: request)
        guard let response = raw as? HTTPURLResponse, response.url?.scheme == "https",
              response.url?.host == allowedHost else { throw CommunityFailure.invalidResponse }
        if response.expectedContentLength > Int64(CommunityDictionaryCache.maximumBytes) { throw CommunityFailure.invalidResponse }
        var result = Data()
        for try await byte in bytes {
            guard result.count < CommunityDictionaryCache.maximumBytes else { throw CommunityFailure.invalidResponse }
            result.append(byte)
        }
        return (result, response)
    }
    private func requireSuccess(_ response: HTTPURLResponse) throws {
        switch response.statusCode {
        case 200...299: return
        case 401: throw CommunityFailure.unauthorized
        case 429: throw CommunityFailure.rateLimited
        case 403 where response.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0" || response.value(forHTTPHeaderField: "Retry-After") != nil:
            throw CommunityFailure.rateLimited
        case 403, 404, 422: throw CommunityFailure.rejected
        default: throw CommunityFailure.http(response.statusCode)
        }
    }
    private func safeMessage(_ error: Error) -> String {
        // Never surface OAuth payloads, headers, URL query parameters, or issue text.
        (error as? CommunityFailure)?.localizedDescription ?? L("community.error.network")
    }
}
#endif
