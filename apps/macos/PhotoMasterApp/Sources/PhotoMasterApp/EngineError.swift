import PhotoMasterLocalization
import Foundation

enum EngineError: LocalizedError {
    case unavailable
    case invalidTarget
    case failed(String)

    static func safeDisplay(_ message: String) -> String {
        if message.contains("restore catalog record count is unsupported") {
            return AppL10n.text("p206a28c0e995", source: "선택한 복구 항목이 지원 범위인 100,000개를 넘습니다. 일부 항목을 선택해 새 계획을 확인해 주세요.")
        }
        if message.contains("restore catalog manifest exceeds size limit") {
            return AppL10n.text("pf9ace2fa8b13", source: "선택한 사진 정보가 지원하는 크기를 넘습니다. 다른 보존 버전이나 일부 항목을 선택해 주세요.")
        }
        if message.contains("restore catalog part exceeds size limit") || message.contains("restore catalog index exceeds size limit") {
            return AppL10n.text("p81cd49aa6fd1", source: "선택한 사진 정보 묶음이 지원하는 크기를 넘습니다. 일부 항목을 선택해 새 계획을 확인해 주세요.")
        }
        // A filename may contain spaces, commas or colons. Once a local path
        // begins, the rest of that diagnostic line is not safe to display.
        let pattern = #"(?:file:///|(?<![A-Za-z0-9:/])/(?!/))[^\r\n]*"#
        guard let expression = try? NSRegularExpression(pattern: pattern) else {
            return AppL10n.text("pc181d65c3ea0", source: "오류 정보를 안전하게 표시할 수 없습니다.")
        }
        let range = NSRange(message.startIndex..., in: message)
        return expression.stringByReplacingMatches(in: message, range: range,
                                                    withTemplate: "[로컬 경로]")
    }

    var errorDescription: String? {
        switch self {
        case .unavailable: AppL10n.text("pd028e6d6c0ff", source: "보존 엔진을 찾을 수 없습니다. 앱 패키지를 다시 설치해 주세요.")
        case .invalidTarget: AppL10n.text("p653feb440c93", source: "저장 위치의 식별 정보가 올바르지 않습니다.")
        case .failed(let message): Self.safeDisplay(message)
        }
    }
}
