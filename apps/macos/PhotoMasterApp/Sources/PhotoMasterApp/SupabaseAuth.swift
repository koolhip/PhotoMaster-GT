import Foundation

/// A project reference, never a caller-supplied URL or a privileged API key.
struct AuthConfiguration: Sendable {
    let reference: String
    let publishableKey: String

    init?(reference: String?, publishableKey: String?) {
        guard let reference, let publishableKey,
              reference.range(of: #"\A[a-z0-9]{20}\z"#, options: .regularExpression) != nil,
              publishableKey.range(of: #"\Asb_publishable_[A-Za-z0-9_-]{20,128}\z"#,
                                   options: .regularExpression) != nil else { return nil }
        self.reference = reference
        self.publishableKey = publishableKey
    }

    static var bundled: Self? {
        let info = Bundle.main.infoDictionary
        return Self(reference: info?["PMSupabaseRef"] as? String,
                    publishableKey: info?["PMSupabasePublishableKey"] as? String)
    }
}

struct AuthSession: Decodable, Sendable {
    struct User: Decodable, Sendable {
        let id: UUID
        let email: String
    }
    let user: User
    let accessToken: String
    let refreshToken: String
    let expiresIn: Int
}

protocol AccountService: Sendable {
    func signIn(email: String, password: String) async throws -> AuthSession
    func refresh(token: String) async throws -> AuthSession
    func logout(accessToken: String) async throws
}

enum AccountError: Error { case rejected, throttled, unavailable, storage }

/// No shared cookies, cache, credentials, or forwarding of passwords or tokens through redirects.
private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct SupabaseAuth: AccountService {
    private let config: AuthConfiguration
    private let transport: @Sendable (URLRequest) async throws -> (Data, URLResponse)
    private static let session: URLSession = {
        let options = URLSessionConfiguration.ephemeral
        options.urlCache = nil
        options.httpCookieStorage = nil
        options.urlCredentialStorage = nil
        options.timeoutIntervalForRequest = 15
        options.timeoutIntervalForResource = 25
        return URLSession(configuration: options, delegate: NoRedirect(), delegateQueue: nil)
    }()

    init(_ config: AuthConfiguration,
         transport: (@Sendable (URLRequest) async throws -> (Data, URLResponse))? = nil) {
        self.config = config
        self.transport = transport ?? { try await Self.session.data(for: $0) }
    }

    func signIn(email: String, password: String) async throws -> AuthSession {
        guard !password.isEmpty else { throw AccountError.rejected }
        let session = try await decode(post("token?grant_type=password", ["email": email, "password": password]))
        guard session.user.email.lowercased() == email.lowercased() else { throw AccountError.rejected }
        return session
    }

    func refresh(token: String) async throws -> AuthSession {
        try await decode(post("token?grant_type=refresh_token", ["refresh_token": token]))
    }

    func logout(accessToken: String) async throws {
        _ = try await post("logout?scope=local", [String:String](), bearer: accessToken)
    }

    private func decode(_ data: Data) throws -> AuthSession {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let session = try? decoder.decode(AuthSession.self, from: data),
              !session.user.email.isEmpty, !session.refreshToken.isEmpty, !session.accessToken.isEmpty,
              session.expiresIn > 0, session.expiresIn <= 604800 else { throw AccountError.unavailable }
        return session
    }

    private func post(_ path: String, _ body: some Encodable, bearer: String? = nil) async throws -> Data {
        guard let url = URL(string: "https://\(config.reference).supabase.co/auth/v1/\(path)") else {
            throw AccountError.unavailable
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(config.publishableKey, forHTTPHeaderField: "apikey")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let bearer { request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization") }
        request.httpBody = try JSONEncoder().encode(body)
        let (data, response) = try await transport(request)
        guard let http = response as? HTTPURLResponse, http.url == url else { throw AccountError.unavailable }
        switch http.statusCode {
        case 200..<300: return data
        case 429: throw AccountError.throttled
        case 400, 401, 403, 422: throw AccountError.rejected
        default: throw AccountError.unavailable
        }
    }
}
