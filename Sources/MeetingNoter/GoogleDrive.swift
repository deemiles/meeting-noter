import Foundation
import AppKit
import Network
import CryptoKit
import Security

// MARK: - Configuration

/// Google's hosts. A debug build can point all of them at a local mock
/// (MEETINGNOTER_GOOGLE_ENDPOINT=http://127.0.0.1:PORT) for the Drive self-test.
enum GoogleEndpoints {
    static let override: String? = {
        #if DEBUG
        return ProcessInfo.processInfo.environment["MEETINGNOTER_GOOGLE_ENDPOINT"]
        #else
        return nil
        #endif
    }()
    static var api: String { override ?? "https://www.googleapis.com" }
    static var oauth: String { override ?? "https://oauth2.googleapis.com" }
    static var accounts: String { override ?? "https://accounts.google.com" }
}

/// The OAuth client of the Google Cloud project. A "Desktop app" client's secret is not
/// really secret (Google says so for installed apps), but it still stays out of the public
/// repository: build-app.sh writes both values into Info.plist from google-oauth.env.
/// `swift run` reads them from the environment instead.
struct GoogleOAuthConfig {
    let clientID: String
    let clientSecret: String

    static var current: GoogleOAuthConfig? {
        let info = Bundle.main.infoDictionary ?? [:]
        let env = ProcessInfo.processInfo.environment
        let id = (info["GoogleClientID"] as? String) ?? env["GOOGLE_CLIENT_ID"]
        let secret = (info["GoogleClientSecret"] as? String) ?? env["GOOGLE_CLIENT_SECRET"]
        guard let id, !id.isEmpty, let secret, !secret.isEmpty else { return nil }
        return GoogleOAuthConfig(clientID: id, clientSecret: secret)
    }
}

enum DriveError: LocalizedError {
    case notConfigured
    case notConnected
    case cancelled
    case authFailed(String)
    case http(Int, String)
    case folderMissing
    case checksumMismatch
    case badResponse

    var errorDescription: String? {
        switch self {
        case .notConfigured: return "Google Drive is not configured in this build."
        case .notConnected: return "Google Drive is not connected."
        case .cancelled: return "Google sign-in was cancelled."
        case .authFailed(let message): return "Google sign-in failed: \(message)"
        case .http(let code, let message): return "Google Drive error \(code): \(message)"
        case .folderMissing: return "The Google Drive folder is gone — choose a folder again in Settings."
        case .checksumMismatch: return "The uploaded video did not match the local file; it stays on this Mac."
        case .badResponse: return "Unexpected response from Google Drive."
        }
    }

    /// Worth retrying later on its own: the network, Google's servers, rate limits.
    var isTransient: Bool {
        if case .http(let code, _) = self { return code >= 500 || code == 429 || code == 408 }
        return false
    }
}

// MARK: - Keychain

enum Keychain {
    private static let service = "com.dmytro.meetingnoter.google" + (GoogleEndpoints.override == nil ? "" : ".selftest")

    static func set(_ value: String?, for account: String) {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(base as CFDictionary)
        guard let value, let data = value.data(using: .utf8) else { return }
        var item = base
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(item as CFDictionary, nil)
    }

    static func get(_ account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

// MARK: - OAuth

/// OAuth 2.0 for installed apps: the system browser, a one-shot loopback listener for the
/// redirect, and PKCE. The Google Picker rides along on the consent screen
/// (`trigger_onepick`), which is how a `drive.file` app gets to use a folder the user
/// already has — that scope alone only sees files the app itself created.
enum GoogleAuth {
    static let scope = "https://www.googleapis.com/auth/drive.file"
    private static var tokenURL: URL { URL(string: "\(GoogleEndpoints.oauth)/token")! }

    struct Grant {
        let refreshToken: String
        let accessToken: String
        let expiresAt: Date
        /// What the user picked in the Picker, if anything.
        let pickedIDs: [String]
    }

    static func authorize(config: GoogleOAuthConfig) async throws -> Grant {
        let verifier = randomURLSafe(bytes: 32)
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URLEncoded
        let stateToken = randomURLSafe(bytes: 16)

        let server = LoopbackServer()
        let port = try await server.start()
        let redirect = "http://127.0.0.1:\(port)"

        var components = URLComponents(string: "\(GoogleEndpoints.accounts)/o/oauth2/v2/auth")!
        components.queryItems = [
            .init(name: "client_id", value: config.clientID),
            .init(name: "redirect_uri", value: redirect),
            .init(name: "response_type", value: "code"),
            .init(name: "scope", value: scope),
            .init(name: "code_challenge", value: challenge),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "access_type", value: "offline"),
            .init(name: "state", value: stateToken),
            // Required by the Picker, and it also guarantees a fresh refresh token.
            .init(name: "prompt", value: "consent"),
            .init(name: "trigger_onepick", value: "true"),
            .init(name: "allow_folder_selection", value: "true"),
            .init(name: "mimetypes", value: "application/vnd.google-apps.folder"),
        ]
        if GoogleEndpoints.override != nil {
            // Self-test: the mock answers with a redirect to the loopback server, which
            // URLSession follows just as a browser would.
            Task { _ = try? await URLSession.shared.data(from: components.url!) }
        } else {
            NSWorkspace.shared.open(components.url!)
        }

        let query = try await server.waitForRedirect()
        await MainActor.run { NSApp?.activate(ignoringOtherApps: true) }

        if let error = query["error"] {
            throw error == "access_denied" ? DriveError.cancelled : DriveError.authFailed(error)
        }
        guard query["state"] == stateToken, let code = query["code"] else {
            throw DriveError.authFailed("no authorization code")
        }

        let token = try await tokenRequest([
            "code": code,
            "client_id": config.clientID,
            "client_secret": config.clientSecret,
            "redirect_uri": redirect,
            "grant_type": "authorization_code",
            "code_verifier": verifier,
        ])
        guard let refresh = token.refresh_token else {
            throw DriveError.authFailed("Google returned no refresh token")
        }
        let picked = (query["picked_file_ids"] ?? "")
            .split(separator: ",").map(String.init).filter { !$0.isEmpty }
        return Grant(
            refreshToken: refresh,
            accessToken: token.access_token,
            expiresAt: Date().addingTimeInterval(TimeInterval(token.expires_in ?? 3600)),
            pickedIDs: picked
        )
    }

    static func refresh(config: GoogleOAuthConfig, refreshToken: String) async throws -> (String, Date) {
        let token = try await tokenRequest([
            "refresh_token": refreshToken,
            "client_id": config.clientID,
            "client_secret": config.clientSecret,
            "grant_type": "refresh_token",
        ])
        return (token.access_token, Date().addingTimeInterval(TimeInterval(token.expires_in ?? 3600)))
    }

    static func revoke(token: String) async {
        var request = URLRequest(url: URL(string: "\(GoogleEndpoints.oauth)/revoke")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = formEncoded(["token": token])
        _ = try? await URLSession.shared.data(for: request)
    }

    private struct TokenResponse: Decodable {
        let access_token: String
        let expires_in: Int?
        let refresh_token: String?
    }

    /// A refresh token that Google no longer accepts — revoked by the user, or expired.
    struct InvalidGrant: Error {}

    private static func tokenRequest(_ fields: [String: String]) async throws -> TokenResponse {
        var request = URLRequest(url: tokenURL)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = formEncoded(fields)
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            let body = String(data: data, encoding: .utf8) ?? ""
            if body.contains("invalid_grant") { throw InvalidGrant() }
            throw DriveError.authFailed("HTTP \(status) \(body.prefix(200))")
        }
        return try JSONDecoder().decode(TokenResponse.self, from: data)
    }

    private static func formEncoded(_ fields: [String: String]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return fields
            .map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }
            .joined(separator: "&")
            .data(using: .utf8)!
    }

    private static func randomURLSafe(bytes count: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        return Data(bytes).base64URLEncoded
    }
}

private extension Data {
    var base64URLEncoded: String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// Accepts exactly one OAuth redirect on 127.0.0.1, answers it with a short page and stops.
private final class LoopbackServer: @unchecked Sendable {
    private var listener: NWListener?
    private var redirectContinuation: CheckedContinuation<[String: String], Error>?
    private let queue = DispatchQueue(label: "meetingnoter.oauth.loopback")
    private var finished = false
    private var startResumed = false
    /// A redirect that arrived before anyone was waiting for it.
    private var early: Result<[String: String], Error>?

    func start() async throws -> UInt16 {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        self.listener = listener

        return try await withCheckedThrowingContinuation { continuation in
            // Every handler runs on `queue`, so a plain property is enough to guard this.
            listener.stateUpdateHandler = { [self] state in
                guard !startResumed else { return }
                switch state {
                case .ready:
                    startResumed = true
                    continuation.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error):
                    startResumed = true
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.handle(connection)
            }
            listener.start(queue: queue)
        }
    }

    /// Waits for the browser to come back. Gives up after ten minutes, so a forgotten tab
    /// does not leave the Connect button spinning forever.
    func waitForRedirect() async throws -> [String: String] {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                if let early = self.early {
                    self.finished = true
                    continuation.resume(with: early)
                    self.queue.asyncAfter(deadline: .now() + 1) { self.listener?.cancel() }
                    return
                }
                self.redirectContinuation = continuation
                self.queue.asyncAfter(deadline: .now() + 600) {
                    self.finish(.failure(DriveError.cancelled))
                }
            }
        }
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, _, _ in
            guard let self else { return }
            let request = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let firstLine = request.components(separatedBy: "\r\n").first ?? ""
            let parts = firstLine.split(separator: " ")
            let target = parts.count > 1 ? String(parts[1]) : "/"

            // Browsers also ask for /favicon.ico; only the redirect carries a query.
            guard let components = URLComponents(string: "http://127.0.0.1\(target)"),
                  let items = components.queryItems, !items.isEmpty else {
                self.respond(connection, status: "404 Not Found", body: "")
                return
            }
            var query: [String: String] = [:]
            for item in items { query[item.name] = item.value ?? "" }

            let ok = query["code"] != nil
            self.respond(connection, status: "200 OK", body: Self.page(ok: ok))
            self.finish(.success(query))
        }
    }

    private func finish(_ result: Result<[String: String], Error>) {
        guard !finished else { return }
        guard let continuation = redirectContinuation else {
            if early == nil { early = result }
            return
        }
        finished = true
        redirectContinuation = nil
        continuation.resume(with: result)
        // Let the response flush before the listener goes away.
        queue.asyncAfter(deadline: .now() + 1) { self.listener?.cancel() }
    }

    private func respond(_ connection: NWConnection, status: String, body: String) {
        let bodyData = Data(body.utf8)
        let head = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\n"
            + "Content-Length: \(bodyData.count)\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(head.utf8) + bodyData, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private static func page(ok: Bool) -> String {
        let title = ok ? "Google Drive connected" : "Google Drive was not connected"
        let text = ok ? "You can close this tab and return to Meeting Noter."
                      : "Nothing changed. You can close this tab and try again from Meeting Noter."
        return """
        <!doctype html><html><head><meta charset="utf-8"><title>Meeting Noter</title>
        <style>body{font:16px -apple-system,system-ui;display:grid;place-items:center;height:100vh;margin:0;
        background:linear-gradient(160deg,#eef0ff,#f8f3ff);color:#1d1d1f}
        div{text-align:center;padding:40px 48px;border-radius:24px;background:#ffffffb0;
        box-shadow:0 10px 40px #5b4bff22}h1{font-size:22px;margin:0 0 8px}p{margin:0;color:#555}</style>
        </head><body><div><h1>\(ok ? "✓ " : "")\(title)</h1><p>\(text)</p></div>
        <script>setTimeout(function(){window.close()},1500)</script></body></html>
        """
    }
}

// MARK: - Drive API

struct DriveFile: Decodable {
    let id: String
    let name: String?
    let mimeType: String?
    let md5Checksum: String?
    let size: String?
    let webViewLink: String?
    let trashed: Bool?

    var isFolder: Bool { mimeType == "application/vnd.google-apps.folder" }
}

/// The handful of Drive v3 calls Meeting Noter needs, over plain URLSession.
actor DriveAPI {
    static let folderMime = "application/vnd.google-apps.folder"
    private static let fileFields = "id,name,mimeType,md5Checksum,size,webViewLink,trashed"
    /// Resumable chunks must be multiples of 256 KiB.
    private static let chunkSize = 32 * 256 * 1024 // 8 MiB

    private let config: GoogleOAuthConfig
    private var accessToken: String?
    private var expiresAt = Date.distantPast
    private let session: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 120
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }()

    /// Called when Google refuses the refresh token, so the UI can ask to reconnect.
    var onSignedOut: (@Sendable () -> Void)?

    init(config: GoogleOAuthConfig, accessToken: String? = nil, expiresAt: Date = .distantPast) {
        self.config = config
        self.accessToken = accessToken
        self.expiresAt = expiresAt
    }

    func setSignedOutHandler(_ handler: @escaping @Sendable () -> Void) { onSignedOut = handler }

    // MARK: Auth

    private func token() async throws -> String {
        if let accessToken, expiresAt.timeIntervalSinceNow > 60 { return accessToken }
        guard let refresh = Keychain.get("refresh_token") else { throw DriveError.notConnected }
        do {
            let (token, expiry) = try await GoogleAuth.refresh(config: config, refreshToken: refresh)
            accessToken = token
            expiresAt = expiry
            return token
        } catch is GoogleAuth.InvalidGrant {
            onSignedOut?()
            throw DriveError.notConnected
        }
    }

    /// Sends a request with a bearer token, refreshing once on 401.
    private func send(_ make: () -> URLRequest, body: Data? = nil) async throws -> (Data, HTTPURLResponse) {
        for attempt in 0..<2 {
            var request = make()
            request.setValue("Bearer \(try await token())", forHTTPHeaderField: "Authorization")
            let (data, response) = if let body {
                try await session.upload(for: request, from: body)
            } else {
                try await session.data(for: request)
            }
            guard let http = response as? HTTPURLResponse else { throw DriveError.badResponse }
            if http.statusCode == 401, attempt == 0 {
                expiresAt = .distantPast
                continue
            }
            return (data, http)
        }
        throw DriveError.notConnected
    }

    private func check(_ data: Data, _ response: HTTPURLResponse) throws {
        guard (200..<300).contains(response.statusCode) else {
            throw DriveError.http(response.statusCode, Self.message(data))
        }
    }

    private static func message(_ data: Data) -> String {
        struct Envelope: Decodable { struct Inner: Decodable { let message: String? }; let error: Inner? }
        if let envelope = try? JSONDecoder().decode(Envelope.self, from: data),
           let message = envelope.error?.message { return message }
        return String(data: data.prefix(200), encoding: .utf8) ?? ""
    }

    private func request(_ method: String, _ url: String, json: [String: Any]? = nil) -> URLRequest {
        var request = URLRequest(url: URL(string: url)!)
        request.httpMethod = method
        if json != nil {
            request.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    // MARK: Metadata

    func userEmail() async throws -> String {
        struct About: Decodable { struct User: Decodable { let emailAddress: String? }; let user: User }
        let (data, response) = try await send {
            request("GET", "\(GoogleEndpoints.api)/drive/v3/about?fields=user(emailAddress)")
        }
        try check(data, response)
        return (try JSONDecoder().decode(About.self, from: data)).user.emailAddress ?? "Google account"
    }

    /// nil when the file is gone or this app may no longer see it.
    func file(_ id: String) async throws -> DriveFile? {
        let (data, response) = try await send {
            request("GET", "\(GoogleEndpoints.api)/drive/v3/files/\(id)?fields=\(Self.fileFields)&supportsAllDrives=true")
        }
        if response.statusCode == 404 || response.statusCode == 403 { return nil }
        try check(data, response)
        return try JSONDecoder().decode(DriveFile.self, from: data)
    }

    func createFolder(name: String, parent: String?) async throws -> DriveFile {
        var metadata: [String: Any] = ["name": name, "mimeType": Self.folderMime]
        if let parent { metadata["parents"] = [parent] }
        let body = try JSONSerialization.data(withJSONObject: metadata)
        let (data, response) = try await send({
            request("POST", "\(GoogleEndpoints.api)/drive/v3/files?fields=\(Self.fileFields)&supportsAllDrives=true",
                    json: metadata)
        }, body: body)
        try check(data, response)
        return try JSONDecoder().decode(DriveFile.self, from: data)
    }

    func trash(_ id: String) async throws {
        let body = try JSONSerialization.data(withJSONObject: ["trashed": true])
        let (data, response) = try await send({
            request("PATCH", "\(GoogleEndpoints.api)/drive/v3/files/\(id)?supportsAllDrives=true",
                    json: ["trashed": true])
        }, body: body)
        if response.statusCode == 404 { return }
        try check(data, response)
    }

    // MARK: Small files

    /// Creates a small file, or replaces the contents of an existing one.
    func put(_ data: Data, name: String, mimeType: String, parent: String, existing: String?) async throws -> DriveFile {
        if let existing {
            let (body, response) = try await send({
                var request = request("PATCH",
                    "\(GoogleEndpoints.api)/upload/drive/v3/files/\(existing)?uploadType=media&fields=\(Self.fileFields)&supportsAllDrives=true")
                request.setValue(mimeType, forHTTPHeaderField: "Content-Type")
                return request
            }, body: data)
            // The file was removed in Drive: fall through and make a new one.
            if response.statusCode != 404 {
                try check(body, response)
                return try JSONDecoder().decode(DriveFile.self, from: body)
            }
        }

        let boundary = "meetingnoter-\(UUID().uuidString)"
        let metadata = try JSONSerialization.data(withJSONObject: ["name": name, "parents": [parent]])
        var multipart = Data()
        multipart.append(Data("--\(boundary)\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n".utf8))
        multipart.append(metadata)
        multipart.append(Data("\r\n--\(boundary)\r\nContent-Type: \(mimeType)\r\n\r\n".utf8))
        multipart.append(data)
        multipart.append(Data("\r\n--\(boundary)--\r\n".utf8))

        let (body, response) = try await send({
            var request = request("POST",
                "\(GoogleEndpoints.api)/upload/drive/v3/files?uploadType=multipart&fields=\(Self.fileFields)&supportsAllDrives=true")
            request.setValue("multipart/related; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            return request
        }, body: multipart)
        try check(body, response)
        return try JSONDecoder().decode(DriveFile.self, from: body)
    }

    // MARK: Resumable upload

    /// Uploads a large file in chunks. `session` resumes an earlier upload (sessions live
    /// for about a week); `onSession` hands out a new one so it can be saved for next launch.
    func uploadResumable(
        fileURL: URL,
        name: String,
        mimeType: String,
        parent: String,
        session existingSession: String?,
        onSession: @Sendable (String) -> Void,
        onProgress: @Sendable (Double) -> Void
    ) async throws -> DriveFile {
        let total = Int64((try FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? NSNumber)?.int64Value ?? 0)
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }

        var sessionURL = existingSession
        var offset: Int64 = 0

        if let current = sessionURL {
            switch try await uploadStatus(session: current, total: total) {
            case .complete(let file): return file
            case .incomplete(let received): offset = received
            case .expired: sessionURL = nil
            }
        }
        if sessionURL == nil {
            sessionURL = try await startSession(name: name, mimeType: mimeType, parent: parent, total: total)
            onSession(sessionURL!)
            offset = 0
        }
        let session = sessionURL!
        onProgress(total > 0 ? Double(offset) / Double(total) : 0)

        var failures = 0
        while true {
            try Task.checkCancellation()
            let length = Int(min(Int64(Self.chunkSize), total - offset))
            try handle.seek(toOffset: UInt64(offset))
            let chunk = length > 0 ? (try handle.read(upToCount: length) ?? Data()) : Data()

            do {
                var request = URLRequest(url: URL(string: session)!)
                request.httpMethod = "PUT"
                request.setValue(
                    total == 0 ? "bytes */0" : "bytes \(offset)-\(offset + Int64(chunk.count) - 1)/\(total)",
                    forHTTPHeaderField: "Content-Range"
                )
                let (data, response) = try await self.session.upload(for: request, from: chunk)
                guard let http = response as? HTTPURLResponse else { throw DriveError.badResponse }

                switch http.statusCode {
                case 200, 201:
                    onProgress(1)
                    return try JSONDecoder().decode(DriveFile.self, from: data)
                case 308:
                    offset = Self.receivedBytes(http) ?? (offset + Int64(chunk.count))
                    failures = 0
                    onProgress(Double(offset) / Double(max(total, 1)))
                case 404, 410:
                    throw DriveError.http(http.statusCode, "upload session expired")
                default:
                    throw DriveError.http(http.statusCode, Self.message(data))
                }
            } catch let error as DriveError where !error.isTransient {
                throw error
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Network hiccup or a 5xx: ask the server where it got to and carry on.
                failures += 1
                if failures > 5 { throw error }
                try await Task.sleep(for: .seconds(Double(1 << failures)))
                switch try await uploadStatus(session: session, total: total) {
                case .complete(let file): return file
                case .incomplete(let received): offset = received
                case .expired: throw DriveError.http(404, "upload session expired")
                }
            }
        }
    }

    private enum UploadStatus {
        case complete(DriveFile)
        case incomplete(Int64)
        case expired
    }

    private func uploadStatus(session: String, total: Int64) async throws -> UploadStatus {
        var request = URLRequest(url: URL(string: session)!)
        request.httpMethod = "PUT"
        request.setValue("bytes */\(total)", forHTTPHeaderField: "Content-Range")
        let (data, response) = try await self.session.upload(for: request, from: Data())
        guard let http = response as? HTTPURLResponse else { throw DriveError.badResponse }
        switch http.statusCode {
        case 200, 201: return .complete(try JSONDecoder().decode(DriveFile.self, from: data))
        case 308: return .incomplete(Self.receivedBytes(http) ?? 0)
        case 404, 410: return .expired
        default: throw DriveError.http(http.statusCode, Self.message(data))
        }
    }

    private func startSession(name: String, mimeType: String, parent: String, total: Int64) async throws -> String {
        let metadata: [String: Any] = ["name": name, "parents": [parent]]
        let body = try JSONSerialization.data(withJSONObject: metadata)
        let (data, response) = try await send({
            var request = request("POST",
                "\(GoogleEndpoints.api)/upload/drive/v3/files?uploadType=resumable&fields=\(Self.fileFields)&supportsAllDrives=true",
                json: metadata)
            request.setValue(mimeType, forHTTPHeaderField: "X-Upload-Content-Type")
            request.setValue(String(total), forHTTPHeaderField: "X-Upload-Content-Length")
            return request
        }, body: body)
        try check(data, response)
        guard let location = response.value(forHTTPHeaderField: "Location") else { throw DriveError.badResponse }
        return location
    }

    /// `Range: bytes=0-42` means 43 bytes arrived. No header means none did.
    private static func receivedBytes(_ response: HTTPURLResponse) -> Int64? {
        guard let range = response.value(forHTTPHeaderField: "Range"),
              let last = range.split(separator: "-").last,
              let end = Int64(last) else { return response.value(forHTTPHeaderField: "Range") == nil ? 0 : nil }
        return end + 1
    }

    // MARK: Download

    func download(_ id: String, to destination: URL) async throws {
        var request = URLRequest(url: URL(string: "\(GoogleEndpoints.api)/drive/v3/files/\(id)?alt=media&supportsAllDrives=true")!)
        request.setValue("Bearer \(try await token())", forHTTPHeaderField: "Authorization")
        let (temporary, response) = try await session.download(for: request)
        guard let http = response as? HTTPURLResponse else { throw DriveError.badResponse }
        guard http.statusCode == 200 else {
            let data = (try? Data(contentsOf: temporary)) ?? Data()
            throw DriveError.http(http.statusCode, Self.message(data))
        }
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: temporary, to: destination)
    }
}

// MARK: - Checksums

enum FileChecksum {
    /// MD5 of a file, read in pieces so an hour of video never sits in memory at once.
    static func md5(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = Insecure.MD5()
        while let chunk = try handle.read(upToCount: 4 * 1024 * 1024), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
