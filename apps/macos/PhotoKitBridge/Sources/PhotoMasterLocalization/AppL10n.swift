import Foundation

/// Translates application-owned templates; interpolation values (names, paths, diagnostics) remain opaque.
public enum AppL10n {
    public static let supportedLanguages = ["en", "ko", "ja", "zh-Hans", "zh-Hant", "es", "fr", "de", "pt", "it"]
    public static let language = resolve(preferredLanguages: initialLanguages())
    private static func initialLanguages() -> [String] {
        #if DEBUG
        // Isolated QA bundles can exercise real native menus without changing the Mac's language.
        if let code=Bundle.main.infoDictionary?["PhotoMasterDevelopmentLanguage"] as? String { return [code] }
        #endif
        return Locale.preferredLanguages
    }
    public static var locale: Locale { Locale(identifier: language) }

    public static func resolve(preferredLanguages: [String]) -> String {
        let tag = (preferredLanguages.first ?? "en").replacingOccurrences(of:"_",with:"-").lowercased()
        let parts = tag.split(separator:"-").map(String.init)
        guard let base=parts.first else { return "en" }
        if base == "zh" {
            if parts.contains("hant") { return "zh-Hant" }
            if parts.contains("hans") { return "zh-Hans" }
            return parts.contains(where:{ ["tw","hk","mo"].contains($0) }) ? "zh-Hant" : "zh-Hans"
        }
        return supportedLanguages.contains(base) ? base : "en"
    }

    /// Keeps native AppKit/SwiftUI menus in the same language without changing saved system/app preferences.
    public static func configureApplicationLanguage() {
        var domain=UserDefaults.standard.volatileDomain(forName:UserDefaults.argumentDomain)
        domain["AppleLanguages"]=[language]
        UserDefaults.standard.setVolatileDomain(domain,forName:UserDefaults.argumentDomain)
    }

    public struct Source: ExpressibleByStringLiteral, ExpressibleByStringInterpolation, Sendable {
        public let template: String
        public let arguments: [String]
        public init(stringLiteral value: String) { template=value; arguments=[] }
        public init(stringInterpolation value: StringInterpolation) { template=value.template; arguments=value.arguments }
        public struct StringInterpolation: StringInterpolationProtocol, Sendable {
            var template=""
            var arguments:[String]=[]
            public init(literalCapacity:Int, interpolationCount:Int) { template.reserveCapacity(literalCapacity); arguments.reserveCapacity(interpolationCount) }
            public mutating func appendLiteral(_ literal:String) { template += literal }
            public mutating func appendInterpolation<T>(_ value:T) {
                template += "{{\(arguments.count)}}"; arguments.append(String(describing:value))
            }
        }
    }

    private static let catalogs: [String: [String:String]] = {
        // Native SwiftPM looks beside the executable or in its build directory.
        // Packaged apps carry their resource bundle under Contents/Resources.
        let bundle = Bundle.main.url(forResource: "PhotoKitBridge_PhotoMasterLocalization", withExtension: "bundle")
            .flatMap { Bundle(url: $0) } ?? Bundle.module
        var result:[String:[String:String]]=[:]
        for code in supportedLanguages {
            if let url=bundle.url(forResource:code,withExtension:"json",subdirectory:"Catalogs"),
               let data=try? Data(contentsOf:url), let values=try? JSONDecoder().decode([String:String].self,from:data) {
                result[code]=values
            }
        }
        return result
    }()

    public static func catalog(_ language:String) -> [String:String] { catalogs[resolve(preferredLanguages:[language])] ?? [:] }

    public static func text(_ key:String, source:Source, language:String = AppL10n.language) -> String {
        let code=resolve(preferredLanguages:[language])
        if code == "ko", key.hasPrefix("p") { return render(source.template,arguments:source.arguments) }
        let value=translation(key,code:code)
        // A missing English key is a packaging/development error; never silently fall back to Korean.
        guard let value else { return "Message unavailable [\(key)]" }
        return render(value, arguments:source.arguments)
    }

    public static func message(_ key:String, arguments:[String]=[], language:String = AppL10n.language) -> String {
        let code=resolve(preferredLanguages:[language])
        return render(translation(key,code:code) ?? "Message unavailable [\(key)]",arguments:arguments)
    }

    private static func translation(_ key:String,code:String) -> String? {
        if let text=catalogs[code]?[key], !text.isEmpty { return text }
        return catalogs["en"]?[key]
    }

    /// One pass: placeholder-like text in a user's filename is never treated as a second template.
    public static func render(_ template:String, arguments:[String]) -> String {
        let expression=placeholderExpression
        let ns=template as NSString
        var result="", previous=0
        for match in expression.matches(in:template,range:NSRange(location:0,length:ns.length)) {
            result += ns.substring(with:NSRange(location:previous,length:match.range.location-previous))
            let index=Int(ns.substring(with:match.range(at:1))) ?? -1
            result += arguments.indices.contains(index) ? arguments[index] : ns.substring(with:match.range)
            previous=NSMaxRange(match.range)
        }
        result += ns.substring(from:previous)
        return result
    }
    private static let placeholderExpression=try! NSRegularExpression(pattern:#"\{\{([0-9]+)\}\}"#)

    /// Only for explicit UI labels whose stable raw values must remain unchanged in records.
    public static func storedLabel(_ value:String) -> String {
        let originals=catalogs["ko"] ?? [:]
        guard let key=originals.first(where:{$0.value == value && !$0.value.contains("{{")})?.key else { return value }
        return message(key)
    }

    public static func date(_ value:Date) -> String {
        value.formatted(Date.FormatStyle(date:.abbreviated,time:.shortened).locale(locale))
    }
}
