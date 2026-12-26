import Foundation

/// Describes the operation from the visible O and T selections, never from a library path guess.
struct OrganizationInputPresentation {
    enum Operation { case folderOnly, folderPair, libraryOnly, libraryFolder }
    let operation: Operation
    let summary: String
    let language: OrganizationInputLanguage
    private let needsPreparation: Bool
    var primaryTitle: String { needsPreparation ? language[.prepare] : startTitle }
    var startTitle: String {
        language[operation == .folderOnly || operation == .libraryOnly ? .withinReference : .compare]
    }

    init(library: Bool, origin: String?, target: String?, prepared: Bool, language: OrganizationInputLanguage = .current) {
        self.language = language
        if library {
            operation = target == nil ? .libraryOnly : .libraryFolder
            summary = target.map { "\(language[.reference]) · \(language[.photoLibrary]) ↔ \(language[.comparison]) · \($0)" }
                ?? language[.withinReference]
        } else {
            operation = target == nil ? .folderOnly : .folderPair
            summary = origin == nil ? language[.selectReference] : target.map { "\(language[.reference]) · \(origin ?? "") ↔ \(language[.comparison]) · \($0)" }
                ?? language[.withinReference]
        }
        needsPreparation = library && !prepared
    }
}
