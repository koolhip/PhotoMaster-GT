import Foundation

extension AppL10n {
    /// Translate app-owned messages restored from older receipts. Call only for message fields, never filenames.
    public static func storedMessage(_ value:String, language:String = AppL10n.language) -> String {
        storedMessages.translate(value,to:resolve(preferredLanguages:[language]))
    }
    private static let storedMessages=StoredMessages()
}

private final class StoredMessages: @unchecked Sendable {
    private struct Pattern {
        let key:String
        let identity:String
        let template:String
        let prefix:String
        let suffix:String
        let indices:[Int]
        let literalCount:Int
    }
    private let exact:[String:String]
    private let buckets:[String:[Pattern]]
    private let leading:[Pattern]
    private let lock=NSLock()
    private var expressions:[String:NSRegularExpression]=[:]
    private var results:[String:String]=[:]
    private let placeholders=try! NSRegularExpression(pattern:#"\{\{([0-9]+)\}\}"#)
    init() {
        var exact:[String:String]=[:], buckets:[String:[Pattern]]=[:], leading:[Pattern]=[]
        var seen=Set<String>()
        for code in AppL10n.supportedLanguages {
            for (key,text) in AppL10n.catalog(code).sorted(by:{$0.key<$1.key}) {
                guard seen.insert(text).inserted else { continue }
                let ns=text as NSString
                let matches=placeholders.matches(in:text,range:NSRange(location:0,length:ns.length))
                if matches.isEmpty { exact[text]=key; continue }
                let prefix=ns.substring(to:matches[0].range.location),suffix=ns.substring(from:NSMaxRange(matches.last!.range))
                let pattern=Pattern(key:key,identity:code+":"+key,template:text,prefix:prefix,suffix:suffix,
                                    indices:matches.compactMap{Int(ns.substring(with:$0.range(at:1)))}, literalCount:ns.length-matches.reduce(0){$0+$1.range.length})
                if let first=prefix.first { buckets[String(first),default:[]].append(pattern) }
                else { leading.append(pattern) }
            }
        }
        self.exact=exact; self.buckets=buckets; self.leading=leading
    }
    func translate(_ value:String,to language:String) -> String {
        if let key=exact[value] { return AppL10n.message(key,language:language) }
        guard !value.isEmpty,value.utf8.count<=32_768 else { return value }
        let cacheKey=language+":"+value
        lock.lock(); let cached=results[cacheKey];lock.unlock()
        if let cached { return cached }
        let candidates=((buckets[String(value.first!)] ?? [])+leading).sorted {
            $0.literalCount == $1.literalCount ? $0.identity < $1.identity : $0.literalCount > $1.literalCount
        }
        for candidate in candidates where value.hasPrefix(candidate.prefix) && value.hasSuffix(candidate.suffix) {
            let expression=expression(candidate)
            let ns=value as NSString
            guard let match=expression.firstMatch(in:value,range:NSRange(location:0,length:ns.length)),NSMaxRange(match.range)==ns.length else { continue }
            var arguments=Array(repeating:"",count:(candidate.indices.max() ?? -1)+1)
            for (offset,index) in candidate.indices.enumerated() { arguments[index]=ns.substring(with:match.range(at:offset+1)) }
            let translated=AppL10n.message(candidate.key,arguments:arguments,language:language)
            lock.lock()
            if results.count>=256 { results.removeAll(keepingCapacity:true) }
            if value.utf8.count<=2_048 { results[cacheKey]=translated }
            lock.unlock()
            return translated
        }
        return value
    }
    private func expression(_ pattern:Pattern) -> NSRegularExpression {
        lock.lock();let cached=expressions[pattern.identity];lock.unlock()
        if let cached { return cached }
        let ns=pattern.template as NSString
        var previous=0,body="\\A"
        for match in placeholders.matches(in:pattern.template,range:NSRange(location:0,length:ns.length)) {
            body += NSRegularExpression.escapedPattern(for:ns.substring(with:NSRange(location:previous,length:match.range.location-previous)))+"(.*?)"
            previous=NSMaxRange(match.range)
        }
        body += NSRegularExpression.escapedPattern(for:ns.substring(from:previous))+"\\z"
        let value=try! NSRegularExpression(pattern:body,options:.dotMatchesLineSeparators)
        lock.lock()
        if expressions.count>=128 { expressions.removeAll(keepingCapacity:true) }
        expressions[pattern.identity]=value;lock.unlock()
        return value
    }
}
