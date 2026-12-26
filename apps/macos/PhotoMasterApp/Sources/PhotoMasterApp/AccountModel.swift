import Combine
import Foundation

enum AccountPhase { case signedOut, signedIn }
enum AccountMessage {
    case notConfigured, invalidEmail, invalidCredentials, rateLimited, unavailable, sessionExpired, storageFailure
}

/// Authentication only supplies account status. No photo model, folder or catalog data enters this type.
@MainActor
final class AccountModel: ObservableObject {
    @Published var email = ""
    @Published private(set) var phase: AccountPhase = .signedOut
    @Published private(set) var message: AccountMessage?
    @Published private(set) var isBusy = false

    private let api: (any AccountService)?
    private let store: any LoginStore
    private var session: AuthSession?
    private var operation = UUID()
    private var renewal: Task<Void, Never>?
    private var restoring = false
    private var cancelledWhileSaving = false
    private var saving = false
    @Published private var committing = false
    private var validUntil = Date.distantPast

    convenience init() {
        let config = AuthConfiguration.bundled
        self.init(api: config.map { SupabaseAuth($0) },
                  store: AccountKeychain(reference: config?.reference ?? "disabled"))
    }

    init(api: (any AccountService)?, store: any LoginStore) {
        self.api = api
        self.store = store
    }

    var isConfigured: Bool { api != nil }
    var canCancel: Bool { isBusy && phase == .signedOut && !restoring && !committing }
    var canSignIn: Bool { isConfigured && !isBusy && phase == .signedOut && !address.isEmpty }
    private var address: String { email.trimmingCharacters(in: .whitespacesAndNewlines) }

    func signIn(password: String) async {
        guard let api, canSignIn, !Task.isCancelled else { return }
        let address = self.address
        guard address.utf8.count <= 254,
              address.range(of: #"\A[^\s@]+@[^\s@]+\.[^\s@]+\z"#, options: .regularExpression) != nil
        else { message = .invalidEmail; return }
        guard !password.isEmpty else { message = .invalidCredentials; return }
        email = address
        let id = begin()
        defer { finish(id) }
        do {
            let result = try await api.signIn(email: address, password: password)
            try await accept(result, id: id)
        } catch AccountError.rejected {
            if id == operation { message = .invalidCredentials }
        } catch { report(error, id: id) }
    }

    func restore() async {
        guard let api, !isBusy else { return }
        guard phase != .signedIn || Date() >= validUntil else { return }
        restoring = true
        let id = begin()
        defer { restoring = false; finish(id) }
        do {
            // Nothing in the provisional slot may ever become a refresh request.
            if let abandoned = try await store.read(.provisional) {
                try await store.remove(ifMatching: abandoned, from: .provisional)
            }
            guard let saved = try await store.read(.session) else {
                if id == operation { reset() }
                return
            }
            guard id == operation else { return }
            do {
                let result = try await api.refresh(token: saved.token)
                guard saved.userID == result.user.id else { throw AccountError.rejected }
                try await accept(result, id: id)
            } catch AccountError.rejected {
                guard id == operation else { return }
                try await store.remove(ifMatching: saved, from: .session)
                guard id == operation else { return }
                reset()
                message = .sessionExpired
            }
        } catch {
            guard id == operation else { return }
            reset()
            report(error, id: id)
        }
    }

    func cancel() {
        guard canCancel else { return }
        // Keep the operation busy until a provisional write has rolled back.
        // Reopening Settings must not refresh the login the user just cancelled.
        if saving {
            cancelledWhileSaving = true
        } else {
            operation = UUID()
            isBusy = false
        }
        reset()
    }

    func signOut() async {
        guard let api, let session, !isBusy else { return }
        let id = begin()
        defer { finish(id) }
        do {
            try await store.remove(ifMatching: SavedLogin(userID: session.user.id, token: session.refreshToken), from: .session)
        } catch {
            message = .storageFailure
            scheduleRenewal()
            return
        }
        reset()
        // A network failure must not restore a locally signed-out account.
        do { try await api.logout(accessToken: session.accessToken) }
        catch { report(error, id: id) }
    }

    private func accept(_ result: AuthSession, id: UUID) async throws {
        guard id == operation else { return }
        let saved = SavedLogin(userID: result.user.id, token: result.refreshToken)
        cancelledWhileSaving = false
        saving = true
        defer { committing = false; saving = false }
        if !restoring {
            try await store.write(saved, to: .provisional)
            try await store.remove(ifMatching: saved, from: .provisional)
            guard !cancelledWhileSaving, id == operation, !Task.isCancelled else { return }
        }
        // The final publish and refresh-token rotation are not cancellable.
        // Keep the last committed session intact until this boundary.
        committing = true
        try await store.write(saved, to: .session)
        session = result
        email = result.user.email
        phase = .signedIn
        validUntil = Date().addingTimeInterval(TimeInterval(max(result.expiresIn / 2, result.expiresIn - 60)))
        scheduleRenewal()
    }

    private func scheduleRenewal() {
        renewal?.cancel()
        let interval = max(1, validUntil.timeIntervalSinceNow)
        renewal = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(interval)) }
            catch { return }
            guard self?.phase == .signedIn else { return }
            await self?.restore()
        }
    }

    private func reset() {
        renewal?.cancel()
        renewal = nil
        session = nil
        email = ""
        message = nil
        phase = .signedOut
    }

    private func begin() -> UUID {
        operation = UUID()
        message = nil
        isBusy = true
        return operation
    }

    private func finish(_ id: UUID) {
        if operation == id { isBusy = false }
    }

    private func report(_ error: Error, id: UUID) {
        guard id == operation else { return }
        switch error {
        case AccountError.storage: message = .storageFailure
        case AccountError.throttled: message = .rateLimited
        default: message = .unavailable
        }
    }
}
