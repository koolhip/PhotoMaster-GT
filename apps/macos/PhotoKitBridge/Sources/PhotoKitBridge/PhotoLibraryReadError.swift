import PhotoMasterLocalization
import Foundation

public enum PhotoKitBundleError: LocalizedError {
    case accessDenied, assetChanged
    public var errorDescription: String? {
        switch self {
        case .accessDenied: AppL10n.text("pff3f3733c87f", source: "사진 보관함 접근 권한이 없습니다.")
        case .assetChanged: AppL10n.message("p8bf14c1a427b")
        }
    }
}
