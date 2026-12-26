import Foundation
import SwiftUI
import XCTest
@testable import PhotoMasterApp

private actor TestLoginStore: LoginStore {
    private var items = [LoginSlot: SavedLogin]()
    var failure = false
    private var suspendNextWrite = false
    private var pendingWrite: CheckedContinuation<Void, Never>?
    func pauseNextWrite() { suspendNextWrite = true }
    func isWriting() -> Bool { pendingWrite != nil }
    func finishWrite() {
        pendingWrite?.resume()
        pendingWrite = nil
    }
    func fail(_ value: Bool) { failure = value }
    func read(_ slot: LoginSlot = .session) -> SavedLogin? { items[slot] }
    func write(_ login: SavedLogin, to slot: LoginSlot = .session) async throws {
        guard !failure else { throw AccountError.storage }
        items[slot] = login
        if suspendNextWrite {
            suspendNextWrite = false
            await withCheckedContinuation { pendingWrite = $0 }
        }
    }
    func remove(ifMatching login: SavedLogin, from slot: LoginSlot) throws {
        guard !failure else { throw AccountError.storage }
        if items[slot] == login { items[slot] = nil }
    }
}

private actor ResponseQueue {
    var requests = [URLRequest]()
    private var responses: [(Int, String)]
    private var blocked = false
    private var pending: CheckedContinuation<Void, Never>?

    init(_ responses: [(Int, String)]) { self.responses = responses }
    func pause() { blocked = true }
    func isPaused() -> Bool { pending != nil }
    func resume() {
        blocked = false
        pending?.resume()
        pending = nil
    }

    func reply(_ request: URLRequest) async throws -> (Data, URLResponse) {
        requests.append(request)
        guard !responses.isEmpty else { throw AccountError.unavailable }
        let (status, body) = responses.removeFirst()
        if blocked { await withCheckedContinuation { pending = $0 } }
        return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status,
                                                httpVersion: nil, headerFields: nil)!)
    }
}

@MainActor
final class AccountTests: XCTestCase {
    private let config = AuthConfiguration(reference: "abcdefghijklmnopqrst",
        publishableKey: "sb_publishable_abcdefghijklmnopqrstuvwxyz")!
    private let address = "fixture@example.invalid"
    private let session = #"{"user":{"email":"fixture@example.invalid","id":"00000000-1111-2222-3333-444444444444"},"access_token":"access","refresh_token":"refresh","expires_in":3600}"#

    private func model(_ queue: ResponseQueue, _ store: TestLoginStore) -> AccountModel {
        AccountModel(api: SupabaseAuth(config) { try await queue.reply($0) }, store: store)
    }

    private let password = "  Fixture-암호 42!  "

    private func signIn(_ account: AccountModel) async {
        account.email = "  \(address) "
        await account.signIn(password: password)
    }

    func testRejectsNonProjectHostsAndPrivilegedKeys() {
        for value in ["", "bad.site", "user@host", config.reference + "\n", "https://other.test/"] {
            XCTAssertNil(AuthConfiguration(reference: value, publishableKey: config.publishableKey))
        }
        for key in ["", "sb_secret_abcdefghijklmnopqrstuvwxyz", "legacy.jwt.here", config.publishableKey + "\r"] {
            XCTAssertNil(AuthConfiguration(reference: config.reference, publishableKey: key))
        }
    }

    func testOfflineAppAndInvalidInputsMakeNoRequests() async {
        let store = TestLoginStore()
        let disabled = AccountModel(api: nil, store: store)
        disabled.email = address
        XCTAssertFalse(disabled.canSignIn)
        await disabled.restore()
        await disabled.signIn(password: password)
        XCTAssertEqual(disabled.phase, .signedOut)
        let queue = ResponseQueue([(200, "{}")])
        let account = model(queue, store)
        account.email = "not an email"
        await account.signIn(password: password)
        XCTAssertEqual(account.message, .invalidEmail)
        account.email = address
        await account.signIn(password: "")
        XCTAssertEqual(account.message, .invalidCredentials)
        let calls = await queue.requests
        XCTAssertTrue(calls.isEmpty)
    }

    private enum Entry { case direct, paste, completion, replacement }

    func testSettingsSubmitsTypedCredentials() async throws {
        try await verifySubmission(.direct)
    }

    func testSettingsSubmitsPastedCredentials() async throws {
        try await verifySubmission(.paste)
    }

    func testSettingsSubmitsCompletedCredentials() async throws {
        try await verifySubmission(.completion)
    }

    func testSettingsSubmitsReplacedValuesOnceAndClearsPassword() async throws {
        try await verifySubmission(.replacement)
    }

    private func verifySubmission(_ entry: Entry) async throws {
        _ = NSApplication.shared
        let queue = ResponseQueue([(400, "{}")])
        let account = model(queue, TestLoginStore())
        let host = NSHostingView(rootView: AccountView(account: account))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        func input(_ id: String, in view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.accessibilityIdentifier() == id { return field }
            for child in view.subviews {
                if let field = input(id, in: child) { return field }
            }
            return nil
        }
        let email = try XCTUnwrap(input("account.email", in: host))
        let secure = try XCTUnwrap(input("account.password", in: host) as? NSSecureTextField)
        XCTAssertFalse(email.isEnabled || secure.isEnabled)
        email.setAccessibilityValue("premature@example.invalid")
        XCTAssertTrue(account.email.isEmpty)
        for _ in 0..<100 {
            try await Task.sleep(for: .milliseconds(10))
            host.layoutSubtreeIfNeeded()
            if email.isEnabled && secure.isEnabled { break }
        }
        XCTAssertTrue(email.isEnabled && secure.isEnabled)
        func edit(_ field: NSTextField) throws -> NSTextView {
            XCTAssertTrue(window.makeFirstResponder(field))
            return try XCTUnwrap(field.currentEditor() as? NSTextView)
        }
        switch entry {
        case .direct:
            for (field, value) in [(email, address), (secure as NSTextField, password)] {
                let editor = try edit(field)
                for c in value { editor.insertText(String(c), replacementRange: editor.selectedRange()) }
            }
        case .paste:
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            for (field, value) in [(email, address), (secure as NSTextField, password)] {
                let editor = try edit(field)
                board.clearContents()
                XCTAssertTrue(board.setString(value, forType: .string))
                XCTAssertTrue(editor.readSelection(from: board, type: .string))
            }
        case .completion:
            let editor = try edit(email)
            editor.insertText("fix", replacementRange: editor.selectedRange())
            editor.insertCompletion(address, forPartialWordRange: NSRange(location: 0, length: 3),
                                    movement: NSTextMovement.return.rawValue, isFinal: true)
            secure.objectValue = password
        case .replacement:
            email.setAccessibilityValue("first@example.invalid")
            secure.stringValue = "old"
            email.setAccessibilityValue(address)
            secure.setAccessibilityValue(password)
        }
        XCTAssertEqual(account.email, address)
        XCTAssertTrue(account.canSignIn)
        XCTAssertTrue(secure.stringValue == password)
        XCTAssertTrue(window.makeFirstResponder(secure))
        let editor = try XCTUnwrap(secure.currentEditor() as? NSTextView)
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        for _ in 0..<100 {
            host.layoutSubtreeIfNeeded()
            if account.message != nil && secure.stringValue.isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let calls = await queue.requests
        XCTAssertEqual(calls.count, 1)
        let payload = try XCTUnwrap(calls.first?.httpBody)
        XCTAssertEqual(try JSONDecoder().decode([String:String].self, from: payload),
                       ["email": address, "password": password])
        XCTAssertTrue(secure.stringValue.isEmpty)
        XCTAssertEqual(account.phase, .signedOut)
    }

    func testExistingAccountOnlyAndNoPhotoPayloadAcrossLoginRefreshLogout() async throws {
        let rotated = session.replacingOccurrences(of: #""refresh""#, with: #""rotated""#)
        let queue = ResponseQueue([(200,session),(200,rotated),(204,"")])
        let store = TestLoginStore()
        let first = model(queue, store)
        await signIn(first)
        XCTAssertEqual(first.phase, .signedIn)
        await first.restore() // Reopening Settings must not rotate a fresh credential.
        let second = model(queue, store)
        await second.restore()
        XCTAssertEqual(second.phase, .signedIn)
        let login = await store.read()
        XCTAssertEqual(login?.token, "rotated")
        await second.signOut()
        let remaining = await store.read()
        XCTAssertNil(remaining)
        XCTAssertEqual(second.phase, .signedOut)
        XCTAssertTrue(second.email.isEmpty)

        let calls = await queue.requests
        XCTAssertEqual(calls.compactMap { $0.url?.absoluteString }, [
            "token?grant_type=password", "token?grant_type=refresh_token", "logout?scope=local"
        ].map { "https://\(config.reference).supabase.co/auth/v1/" + $0 })
        let bodies: [NSDictionary] = [
            ["email": address, "password": password],
            ["refresh_token":"refresh"], [:]
        ]
        for (index, request) in calls.prefix(3).enumerated() {
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField:"apikey"), config.publishableKey)
            XCTAssertEqual(request.value(forHTTPHeaderField:"Authorization"), index == 2 ? "Bearer access" : nil)
            XCTAssertEqual(try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? NSDictionary, bodies[index])
        }
    }

    func testInvalidCredentialsDoNotRevealAccountAndThrottlingStops() async {
        let queue = ResponseQueue([(400,"{}"), (403,"{}"), (429,"{}")])
        let store = TestLoginStore()
        let account = model(queue, store)
        for _ in 0..<2 {
            await signIn(account)
            XCTAssertEqual(account.message, .invalidCredentials)
            XCTAssertEqual(account.phase, .signedOut)
        }
        await signIn(account)
        XCTAssertEqual(account.message, .rateLimited)
        let requests = await queue.requests
        XCTAssertEqual(requests.count, 3)
        let stored = await store.read()
        XCTAssertNil(stored)
    }

    func testPasswordNeverStoredAndNoSecondLoginWhileSignedIn() async throws {
        let queue = ResponseQueue([(200, session)])
        let store = TestLoginStore()
        let account = model(queue, store)
        await signIn(account)
        XCTAssertEqual(account.phase, .signedIn)
        XCTAssertFalse(account.canSignIn)
        await account.signIn(password: password)
        let calls = await queue.requests
        XCTAssertEqual(calls.count, 1)
        let saved = await store.read()
        let data = try JSONEncoder().encode(XCTUnwrap(saved))
        let fields = try JSONDecoder().decode([String:String].self, from: data)
        XCTAssertEqual(Set(fields.keys), ["userID", "token"])
        XCTAssertEqual(fields["token"], "refresh")
        let pending = await store.read(.provisional)
        XCTAssertNil(pending)
    }

    func testRestoredSessionRejectedOrWrongOwnerIsCleared() async {
        for reply in [(400, "{}"), (200, session.replacingOccurrences(of: "444444444444", with: "555555555555"))] {
            let queue = ResponseQueue([(200,session),reply])
            let store = TestLoginStore()
            await signIn(model(queue, store))
            let restart = model(queue, store)
            await restart.restore()
            XCTAssertEqual(restart.message, .sessionExpired)
            XCTAssertEqual(restart.phase, .signedOut)
            let credential = await store.read()
            XCTAssertNil(credential)
        }
    }

    func testStorageFailuresDoNotReportLoginOrLogoutSuccess() async {
        let queue = ResponseQueue([(200,session),(200,session),(503,"")])
        let store = TestLoginStore()
        await store.fail(true)
        let account = model(queue, store)
        await signIn(account)
        XCTAssertEqual(account.message, .storageFailure)
        XCTAssertEqual(account.phase, .signedOut)
        await store.fail(false)
        await signIn(account)
        await store.fail(true)
        await account.signOut()
        XCTAssertEqual(account.message, .storageFailure)
        XCTAssertEqual(account.phase, .signedIn)
        await store.fail(false)
        await account.signOut()
        XCTAssertEqual(account.phase, .signedOut)
        XCTAssertEqual(account.message, .unavailable)
        let remaining = await store.read()
        XCTAssertNil(remaining)
        let offlineRestart = model(queue, store)
        await offlineRestart.restore()
        XCTAssertEqual(offlineRestart.phase, .signedOut)
        let calls = await queue.requests
        XCTAssertEqual(calls.count, 3, "A failed logout request must not trigger automatic login")
    }

    func testForgedAddressMalformedSessionAndRedirectAreNeverAccepted() async {
        for response in [(200, session.replacingOccurrences(of: "fixture@", with: "other@")),
                         (200,"{}"), (307,session)] {
            let store = TestLoginStore()
            let queue = ResponseQueue([response])
            let account = model(queue, store)
            await signIn(account)
            XCTAssertEqual(account.phase, .signedOut)
            let value = await store.read()
            XCTAssertNil(value)
        }
    }

    func testCancelIgnoresLatePasswordSignInForPriorAccount() async {
        for response in [(200,session),(400,"{}")] {
            let queue = ResponseQueue([response, (400,"{}")])
            let store = TestLoginStore()
            let account = model(queue, store)
            account.email = address
            await queue.pause()
            let pending = Task { await account.signIn(password: password) }
            let deadline = ContinuousClock.now + .seconds(5)
            while !(await queue.isPaused()) {
                guard ContinuousClock.now < deadline else {
                    await queue.resume()
                    return XCTFail("Sign-in never started")
                }
                await Task.yield()
            }
            XCTAssertTrue(account.canCancel)
            XCTAssertFalse(account.canSignIn)
            await account.signIn(password: password)
            account.cancel()
            account.email = "other@example.invalid"
            await queue.resume()
            await account.signIn(password: password)
            await pending.value
            XCTAssertEqual(account.email, "other@example.invalid")
            XCTAssertEqual(account.phase, .signedOut)
            XCTAssertEqual(account.message, .invalidCredentials)
            let saved = await store.read()
            XCTAssertNil(saved)
            let calls = await queue.requests
            XCTAssertEqual(calls.count, 2)
        }
    }

    func testOfflineRestoreDoesNotAuthenticateOrLoseRefreshCredential() async {
        let queue = ResponseQueue([(200,session),(503,""),(200,session)])
        let store = TestLoginStore()
        await signIn(model(queue, store))
        let account = model(queue, store)
        await account.restore()
        XCTAssertEqual(account.phase, .signedOut)
        XCTAssertEqual(account.message, .unavailable)
        await account.restore()
        XCTAssertEqual(account.phase, .signedIn)
    }

    func testCancelDuringCredentialWriteCannotRestoreProvisionalLogin() async {
        await checkCancelledWrite(removalFails: false)
    }

    func testCancelledWriteRetriesFailedRemovalBeforeRestore() async {
        await checkCancelledWrite(removalFails: true)
    }

    func testCancelledWriteCannotRefreshAfterRestartEvenIfRemovalFails() async {
        await checkCancelledWrite(removalFails: true, restart: true)
    }

    private func checkCancelledWrite(removalFails: Bool, restart: Bool = false) async {
        let queue = ResponseQueue([(200, session), (200, session)])
        let store = TestLoginStore()
        let account = model(queue, store)
        account.email = address
        await store.pauseNextWrite()
        let verification = Task { await account.signIn(password: password) }
        let deadline = ContinuousClock.now + .seconds(5)
        while !(await store.isWriting()) {
            guard ContinuousClock.now < deadline else {
                await store.finishWrite()
                return XCTFail("Credential write did not start")
            }
            await Task.yield()
        }
        account.cancel()
        await account.restore()
        await store.fail(removalFails)
        await store.finishWrite()
        await verification.value
        let reopened = restart ? model(queue, store) : account
        if removalFails {
            XCTAssertEqual(account.message, .storageFailure)
            let staged = await store.read(.provisional)
            let committed = await store.read(.session)
            XCTAssertNotNil(staged)
            XCTAssertNil(committed)
            await reopened.restore()
            XCTAssertEqual(reopened.message, .storageFailure)
            XCTAssertEqual(reopened.phase, .signedOut)
            await store.fail(false)
            await reopened.restore()
        }
        XCTAssertEqual(reopened.phase, .signedOut)
        XCTAssertEqual(account.phase, .signedOut)
        XCTAssertFalse(account.isBusy)
        XCTAssertTrue(account.email.isEmpty)
        let calls = await queue.requests
        XCTAssertEqual(calls.count, 1)
        let saved = await store.read()
        let pending = await store.read(.provisional)
        XCTAssertNil(saved)
        XCTAssertNil(pending)
    }

    func testOrphanedWriteDoesNotReplacePreviouslyCommittedLogin() async throws {
        let queue = ResponseQueue([(200, session)])
        let store = TestLoginStore()
        let owner = try XCTUnwrap(UUID(uuidString: "00000000-1111-2222-3333-444444444444"))
        try await store.write(SavedLogin(userID: owner, token: "committed"))
        try await store.write(SavedLogin(userID: UUID(), token: "abandoned"), to: .provisional)
        let restarted = model(queue, store)
        await restarted.restore()
        let calls = await queue.requests
        XCTAssertEqual(calls.count, 1)
        let body = try XCTUnwrap(calls.first?.httpBody)
        XCTAssertEqual(try JSONDecoder().decode([String:String].self, from: body), ["refresh_token": "committed"])
        XCTAssertEqual(restarted.phase, .signedIn)
        let pending = await store.read(.provisional)
        XCTAssertNil(pending)
    }

    func testIsolatedMacKeychainRoundTrip() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PM_TEST_AUTH_KEYCHAIN"] == "1")
        let isolated = AccountKeychain(reference: "fixture-" + UUID().uuidString)
        let before = try await isolated.read()
        XCTAssertNil(before)
        let id = UUID()
        let first = SavedLogin(userID: id, token: "dummy")
        let second = SavedLogin(userID: id, token: "rotated-dummy")
        try await isolated.write(first)
        try await isolated.write(second, to: .provisional)
        let committed = try await isolated.read(.session)
        XCTAssertEqual(committed, first)
        try await isolated.remove(ifMatching: second, from: .provisional)
        try await isolated.write(second)
        try await isolated.remove(ifMatching: first)
        let result = try await isolated.read()
        XCTAssertEqual(result, second)
        try await isolated.remove(ifMatching: second)
        let after = try await isolated.read()
        XCTAssertNil(after)
    }
}
