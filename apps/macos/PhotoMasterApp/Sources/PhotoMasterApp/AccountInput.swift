import AppKit
import SwiftUI

/// AppKit can replace a credential without sending the field editor's
/// textDidChange notification. Keep both paths connected to the same binding.
struct AccountInput: NSViewRepresentable {
    enum Kind { case email, password }

    let kind: Kind
    let label: String
    @Binding var text: String
    let submit: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text, submit: submit)
    }

    func makeNSView(context: Context) -> NSTextField {
        let field: NSTextField = kind == .password ? PasswordField() : EmailField()
        field.delegate = context.coordinator
        field.contentType = kind == .password ? .password : .username
        field.setAccessibilityIdentifier(kind == .password ? "account.password" : "account.email")
        field.isBezeled = false
        field.drawsBackground = false
        field.usesSingleLineMode = true
        field.font = .preferredFont(forTextStyle: .body)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        field.placeholderString = label
        field.setAccessibilityLabel(label)
        context.coordinator.submit = submit
        context.coordinator.update(field, text: $text, enabled: isEnabled)
    }

    static func dismantleNSView(_ field: NSTextField, coordinator: Coordinator) {
        field.delegate = nil
        if field is NSSecureTextField { field.stringValue = "" }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        private var text: Binding<String>
        private var updating = false
        var submit: () -> Void

        init(text: Binding<String>, submit: @escaping () -> Void) {
            self.text = text
            self.submit = submit
        }

        func update(_ field: NSTextField, text: Binding<String>, enabled: Bool) {
            updating = true
            defer { updating = false }
            self.text = text
            field.isEnabled = enabled
            if field.stringValue != text.wrappedValue { field.stringValue = text.wrappedValue }
        }

        func changed(_ field: NSTextField) {
            guard !updating, field.isEnabled else { return }
            let value = field.stringValue
            if text.wrappedValue != value { text.wrappedValue = value }
        }

        func controlTextDidBeginEditing(_ notification: Notification) {
            guard let field = notification.object as? NSTextField,
                  let editor = field.currentEditor() as? NSTextView else { return }
            editor.isAutomaticSpellingCorrectionEnabled = false
            editor.isAutomaticTextReplacementEnabled = false
        }

        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSTextField { changed(field) }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard control.isEnabled, command == #selector(NSResponder.insertNewline(_:)), !textView.hasMarkedText() else { return false }
            submit()
            return true
        }
    }

    final class EmailField: NSTextField {
        override var stringValue: String { didSet { (delegate as? Coordinator)?.changed(self) } }
        override var objectValue: Any? { didSet { (delegate as? Coordinator)?.changed(self) } }
        override func setAccessibilityValue(_ value: Any?) {
            guard isEnabled, isEditable, let value = value as? String else { return }
            stringValue = value
        }
    }

    final class PasswordField: NSSecureTextField {
        override var stringValue: String { didSet { (delegate as? Coordinator)?.changed(self) } }
        override var objectValue: Any? { didSet { (delegate as? Coordinator)?.changed(self) } }
        override func setAccessibilityValue(_ value: Any?) {
            guard isEnabled, isEditable, let value = value as? String else { return }
            stringValue = value
        }
    }
}
