import Foundation

/// Shared by read-only library previews; decoding remains bounded at two jobs.
actor ComparisonPreviewGate {
    static let shared=ComparisonPreviewGate()
    private var running=0
    private var waiting:[CheckedContinuation<Void,Never>]=[]
    func acquire() async {
        if running < 2 { running+=1; return }
        await withCheckedContinuation { waiting.append($0) }
    }
    func release() {
        if waiting.isEmpty { running-=1 } else { waiting.removeFirst().resume() }
    }
}
