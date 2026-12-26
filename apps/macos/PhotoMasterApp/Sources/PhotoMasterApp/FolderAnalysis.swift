import PhotoMasterLocalization
import Foundation

enum FolderAnalysis {
    static func formattedBytes(_ value:UInt64) -> String {
        guard let bytes=Int64(exactly:value) else { return AppL10n.text("p4d1fce5aa9f5", source: "\(value) 바이트") }
        return ByteCountFormatter.string(fromByteCount:bytes,countStyle:.file)
    }
}
