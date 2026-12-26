import XCTest
import Foundation
@testable import PhotoMasterLocalization

final class LocalizationTests: XCTestCase {
    func testUnsupportedSystemLanguageFallsBackToEnglishEvenWithSupportedSecondChoice() {
        XCTAssertEqual(AppL10n.resolve(preferredLanguages:["ru-RU","ko"]),"en")
        XCTAssertEqual(AppL10n.resolve(preferredLanguages:[]),"en")
        XCTAssertEqual(AppL10n.resolve(preferredLanguages:["es-MX"]),"es")
        XCTAssertEqual(AppL10n.resolve(preferredLanguages:["zh-Hans-TW"]),"zh-Hans")
        XCTAssertEqual(AppL10n.resolve(preferredLanguages:["zh_HK"]),"zh-Hant")
    }
    func testCatalogsCoverEveryOwnedKeyAndRetainArguments() {
        let base=AppL10n.catalog("en")
        XCTAssertFalse(base.isEmpty)
        let expression=try! NSRegularExpression(pattern:#"\{\{\d+\}\}"#)
        func placeholders(_ value:String)->[String] {
            let ns=value as NSString
            return expression.matches(in:value,range:NSRange(location:0,length:ns.length)).map { ns.substring(with:$0.range) }.sorted()
        }
        for language in AppL10n.supportedLanguages {
            let values=AppL10n.catalog(language)
            XCTAssertEqual(Set(values.keys),Set(base.keys),language)
            for (key,text) in values {
                XCTAssertFalse(text.isEmpty,"\(language):\(key)")
                XCTAssertEqual(placeholders(text),placeholders(base[key]!),"\(language):\(key)")
            }
        }
    }
    func testFilenameCannotBeInterpretedAsAnotherPlaceholder() {
        XCTAssertEqual(AppL10n.render("{{1}} ← {{0}}",arguments:["휴가 {{1}} 日本.jpg","Reference"]),"Reference ← 휴가 {{1}} 日本.jpg")
        let name="사진 {{0}}.jpg"
        let result=AppL10n.text("pe1b78e553404",source:"\(name) 이 사진 남기기",language:"en")
        XCTAssertTrue(result.contains(name))
        XCTAssertFalse(result.contains("이 사진 남기기"))
        XCTAssertEqual(AppL10n.text("pe1b78e553404",source:"\(name) 이 사진 남기기",language:"ru"),result)
    }
    func testStoredKoreanAndEnglishReceiptMessagesFollowNewLanguage() {
        let korean="사본 복원"
        let english=AppL10n.storedMessage(korean,language:"en")
        XCTAssertNotEqual(english,korean)
        XCTAssertEqual(AppL10n.storedMessage(english,language:"ko"),korean)
        let original="새 파일 8개를 O로 가져오고, 중복 6개를 휴지통으로 보냈습니다."
        let translated=AppL10n.storedMessage(original,language:"en")
        XCTAssertNotEqual(translated,original)
        XCTAssertTrue(translated.contains("8")); XCTAssertTrue(translated.contains("6"))
        XCTAssertEqual(AppL10n.storedMessage("external_error_123: /private/사용자.jpg",language:"es"),"external_error_123: /private/사용자.jpg")
    }
    func testSpecificStoredMessageWinsOverShortPrefixTemplate() {
        let message="사진 묶음 2개 · 파일 3개 · 4바이트"
        let translated=AppL10n.storedMessage(message,language:"en")
        XCTAssertEqual(translated,AppL10n.message("pee73886c2f3e",arguments:["2","3","4"],language:"en"))
        XCTAssertFalse(translated.contains("묶음"))
        XCTAssertFalse(translated.contains("파일"))
    }

    func testNativeLanguageConfigurationOnlyChangesVolatileArgumentDomain() {
        let defaults=UserDefaults.standard
        let before=defaults.persistentDomain(forName:UserDefaults.globalDomain)
        let arguments=defaults.volatileDomain(forName:UserDefaults.argumentDomain)
        defer { defaults.setVolatileDomain(arguments,forName:UserDefaults.argumentDomain) }
        AppL10n.configureApplicationLanguage()
        XCTAssertEqual(defaults.volatileDomain(forName:UserDefaults.argumentDomain)["AppleLanguages"] as? [String],[AppL10n.language])
        XCTAssertEqual(before as NSDictionary?,defaults.persistentDomain(forName:UserDefaults.globalDomain) as NSDictionary?)
    }
}
