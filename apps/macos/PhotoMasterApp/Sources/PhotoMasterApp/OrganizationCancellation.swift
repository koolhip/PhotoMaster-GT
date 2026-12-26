import Foundation

/// Cancellation participates in sort comparisons, not just before/after sorting.
enum OrganizationCancellation {
    static func sorted<T>(_ values:[T],by preferred:(T,T)->Bool) throws -> [T] {
        try Task.checkCancellation()
        var comparisons=0
        let result=try values.sorted { a,b in
            comparisons+=1
            if comparisons & 255 == 0 { try Task.checkCancellation() }
            return preferred(a,b)
        }
        try Task.checkCancellation()
        return result
    }
}

/// An interaction can publish once; superseded completions cannot consume a new event.
struct OrganizationInteractionLatency:Sendable {
    private(set) var token=0
    private var started:TimeInterval?
    @discardableResult mutating func begin(at time:TimeInterval)->Int { token+=1;started=time;return token }
    mutating func finish(token requested:Int,at time:TimeInterval)->TimeInterval? {
        guard requested == token,let started else { return nil }
        self.started=nil
        return max(0,time-started)
    }
}
