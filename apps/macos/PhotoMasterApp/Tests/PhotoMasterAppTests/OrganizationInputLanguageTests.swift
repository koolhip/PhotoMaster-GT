import XCTest
@testable import PhotoMasterApp

final class OrganizationInputLanguageTests: XCTestCase {
    func testRegionalLanguagesAndUnsupportedPrimaryLanguage() {
        for (tag, expected) in [("ko-KR","ko"),("en-GB","en"),("ja-JP","ja"),("es-MX","es"),("fr-CA","fr"),("de-DE","de"),("pt-BR","pt"),("it-IT","it")] {
            XCTAssertEqual(OrganizationInputLanguage(preferredLanguages:[tag]).code,expected)
        }
        for tags in [[],["ru-RU"],["ar","ko"],[""]] {
            let language=OrganizationInputLanguage(preferredLanguages:tags)
            XCTAssertEqual(language.code,"en")
            XCTAssertEqual(language[.reference],"Reference photos")
            XCTAssertEqual(language[.comparison],"Photos to compare")
            XCTAssertEqual(OrganizationInputPresentation(library:false,origin:"A",target:"B",prepared:true,language:language).primaryTitle,"Compare photos")
        }
    }
    func testChineseScriptTakesPriorityOverRegion() {
        for tag in ["zh-TW","zh_HK","zh-MO","zh-Hant","zh-Hant-CN"] {
            XCTAssertEqual(OrganizationInputLanguage(preferredLanguages:[tag])[.comparison],"待比較照片")
        }
        for tag in ["zh","zh-CN","zh-SG","zh-Hans","zh-Hans-TW"] {
            XCTAssertEqual(OrganizationInputLanguage(preferredLanguages:[tag])[.comparison],"待比较照片")
        }
    }
    func testAllSupportedInputTermsArePresentAndPreserveUserNames() {
        for tag in ["ko","en","ja","zh-Hans","zh-Hant","es","fr","de","pt","it"] {
            let language=OrganizationInputLanguage(preferredLanguages:[tag])
            for term in OrganizationInputLanguage.Term.allCases { XCTAssertFalse(language[term].isEmpty) }
            let presentation=OrganizationInputPresentation(library:false,origin:"원본 日本",target:"Vacaciones 2026",prepared:true,language:language)
            XCTAssertTrue(presentation.summary.contains("원본 日本"))
            XCTAssertTrue(presentation.summary.contains("Vacaciones 2026"))
            XCTAssertTrue(presentation.summary.contains(language[.reference]))
            XCTAssertTrue(presentation.summary.contains(language[.comparison]))
        }
    }
}
