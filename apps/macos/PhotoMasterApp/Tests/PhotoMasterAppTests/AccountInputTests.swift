import AppKit
import SwiftUI
import XCTest
@testable import PhotoMasterApp

@MainActor
final class AccountInputTests: XCTestCase {
    private let address = "test-input@example.invalid"
    private let secret = "  Test 42!  "

    private final class Values: ObservableObject {
        @Published var email = ""
        @Published var password = ""
        @Published var enabled = true
        var submissions = 0
    }

    private struct Form: View {
        @ObservedObject var values: Values
        var body: some View {
            VStack {
                AccountInput(kind: .email, label: "Email", text: $values.email) { values.submissions += 1 }
                AccountInput(kind: .password, label: "Password", text: $values.password) { values.submissions += 1 }
            }.disabled(!values.enabled)
        }
    }

    private func withForm(_ body: (NSWindow, NSTextField, NSSecureTextField, Values) throws -> Void) throws {
        _ = NSApplication.shared
        let values = Values()
        let host = NSHostingView(rootView: Form(values: values))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 140),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        func fields(_ view: NSView) -> [NSTextField] {
            if let field = view as? NSTextField { return [field] }
            return view.subviews.flatMap { fields($0) }
        }
        let inputs = fields(host)
        let email = try XCTUnwrap(inputs.first { $0.accessibilityIdentifier() == "account.email" })
        let password = try XCTUnwrap(inputs.first { $0.accessibilityIdentifier() == "account.password" } as? NSSecureTextField)
        try body(window, email, password, values)
    }

    func testAccessibilityReplacementAndClear() throws {
        try withForm { window, email, password, values in
            email.setAccessibilityValue(address)
            XCTAssertEqual(values.email, address)
            XCTAssertTrue(window.makeFirstResponder(email))
            email.setAccessibilityValue("next@example.invalid")
            XCTAssertEqual(values.email, "next@example.invalid")
            password.setAccessibilityValue(secret)
            XCTAssertEqual(values.password, secret)
            XCTAssertTrue(window.makeFirstResponder(password))
            XCTAssertEqual(values.email, "next@example.invalid")
            email.setAccessibilityValue("")
            password.setAccessibilityValue("")
            XCTAssertEqual(values.email, "")
            XCTAssertEqual(values.password, "")
            XCTAssertEqual(values.submissions, 0)
        }
    }

    func testAutoFillReplacementWithoutTypingOrFocusChange() throws {
        try withForm { _, email, password, values in
            XCTAssertEqual(email.contentType, .username)
            XCTAssertEqual(password.contentType, .password)
            XCTAssertTrue(try XCTUnwrap(password.cell as? NSSecureTextFieldCell).echosBullets)
            // Simulate credential providers replacing both controls without key events.
            password.stringValue = secret
            email.objectValue = address
            XCTAssertEqual(values.email, address)
            XCTAssertEqual(values.password, secret)
            email.stringValue = "changed@example.invalid"
            password.objectValue = "replacement"
            XCTAssertEqual(values.email, "changed@example.invalid")
            XCTAssertEqual(values.password, "replacement")
            XCTAssertEqual(values.submissions, 0)
        }
    }

    func testAppKitCompletionAndDisabledAccessibilityInput() throws {
        try withForm { window, email, password, values in
            XCTAssertTrue(window.makeFirstResponder(email))
            let editor = try XCTUnwrap(email.currentEditor() as? NSTextView)
            editor.insertText("test", replacementRange: editor.selectedRange())
            editor.insertCompletion(address, forPartialWordRange: NSRange(location: 0, length: 4),
                                    movement: NSTextMovement.return.rawValue, isFinal: true)
            XCTAssertEqual(values.email, address)
            email.isEnabled = false
            password.isEnabled = false
            email.setAccessibilityValue("unexpected@example.invalid")
            password.setAccessibilityValue(secret)
            XCTAssertEqual(email.stringValue, address)
            XCTAssertEqual(values.email, address)
            XCTAssertTrue(values.password.isEmpty)
            XCTAssertEqual(values.submissions, 0)
        }
    }

    func testPasteIntoFieldEditorsUsingPrivatePasteboard() throws {
        try withForm { window, email, password, values in
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            for (field, text) in [(email, address), (password as NSTextField, secret)] {
                XCTAssertTrue(window.makeFirstResponder(field))
                let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
                board.clearContents()
                XCTAssertTrue(board.setString(text, forType: .string))
                XCTAssertTrue(editor.readSelection(from: board, type: .string))
                XCTAssertEqual(field.stringValue, text)
            }
            XCTAssertEqual(values.email, address)
            XCTAssertEqual(values.password, secret)
            XCTAssertEqual(values.submissions, 0)
        }
    }

    func testFieldEditorTypingAndReturn() throws {
        try withForm { window, email, password, values in
            for (field, text) in [(email, address), (password as NSTextField, secret)] {
                XCTAssertTrue(window.makeFirstResponder(field))
                let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
                for c in text { editor.insertText(String(c), replacementRange: editor.selectedRange()) }
            }
            XCTAssertEqual(values.email, address)
            XCTAssertEqual(values.password, secret)
            let editor = try XCTUnwrap(password.currentEditor() as? NSTextView)
            editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            XCTAssertEqual(values.submissions, 1)
        }
    }
}
