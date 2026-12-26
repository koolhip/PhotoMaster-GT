import PhotoMasterLocalization
import Foundation

struct OrganizationLibraryNotice {
    let blocksEmptyResults: Bool
    let libraries: [String]
    var title: String { blocksEmptyResults ? AppL10n.text("pc7d9268dec19", source: "사진 보관함은 아직 검사하지 않았습니다") : AppL10n.text("p3eb99c04838e", source: "사진 보관함 \(libraries.count)개는 검사하지 않았습니다") }
    static func make(filesCount: Int, skippedLibraries: [String], issueCount: Int = 0) -> Self? {
        guard !skippedLibraries.isEmpty else { return nil }
        return .init(blocksEmptyResults: filesCount == 0 && issueCount == 0, libraries: skippedLibraries)
    }
}
