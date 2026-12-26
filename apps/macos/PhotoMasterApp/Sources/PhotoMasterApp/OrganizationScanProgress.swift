import PhotoMasterLocalization
import Foundation

struct OrganizationScanUpdate: Sendable {
    let phase: String
    let title: String
    let current: Int
    let total: Int
    var bytesRead: Int64 = 0
    var totalBytes: Int64 = 0
    var file: String? = nil
}

struct OrganizationScanProgress: Sendable {
    var update: OrganizationScanUpdate
    let started: TimeInterval
    var phaseStarted: TimeInterval
    private struct Sample: Sendable { let time: TimeInterval; let amount: Double }
    private var samples: [Sample]
    private var lastAdvance: TimeInterval
    init(update: OrganizationScanUpdate, started: TimeInterval, phaseStarted: TimeInterval) {
        self.update=update; self.started=started; self.phaseStarted=phaseStarted
        samples=[.init(time:phaseStarted,amount:0)]; lastAdvance=phaseStarted
    }
    private var done: Double { update.totalBytes > 0 ? Double(update.bytesRead) : Double(update.current) }
    private var total: Double { update.totalBytes > 0 ? Double(update.totalBytes) : Double(update.total) }
    mutating func receive(_ next: OrganizationScanUpdate, at now: TimeInterval) {
        let transition = next.phase != update.phase || next.current < update.current || next.bytesRead < update.bytesRead
        if transition {
            phaseStarted=now; samples=[.init(time:now,amount:0)]; lastAdvance=now
        } else if next.current > update.current || next.bytesRead > update.bytesRead { lastAdvance=now }
        update=next
        samples.append(.init(time:now,amount:done))
        while samples.count > 2 && samples[1].time < now-30 { samples.removeFirst() }
    }
    private func window(at now: TimeInterval) -> [Sample] {
        var result=samples
        if result.last?.time != now { result.append(.init(time:now,amount:done)) }
        let cutoff=max(phaseStarted,now-30)
        while result.count > 2 && result[1].time <= cutoff { result.removeFirst() }
        if result.count > 1, result[0].time < cutoff {
            let a=result[0], b=result[1], fraction=(cutoff-a.time)/max(0.001,b.time-a.time)
            result[0] = .init(time:cutoff,amount:a.amount+(b.amount-a.amount)*fraction)
        }
        return result
    }
    func remaining(at now: TimeInterval) -> TimeInterval? {
        guard now-phaseStarted >= 10, now-lastAdvance < 60, total > done, done > 0 else { return nil }
        let points=window(at:now)
        guard let first=points.first, let last=points.last, last.time > first.time, last.amount > first.amount else { return nil }
        let result=(total-done)*(last.time-first.time)/(last.amount-first.amount)
        return result.isFinite ? result : nil
    }
    func timing(at now: TimeInterval) -> String {
        let elapsed=Self.duration(max(0,now-started))
        if now-lastAdvance >= 60 { return AppL10n.text("p01d426c423e8", source: "경과 \(elapsed) · 응답 대기 · 마지막 진행 \(Self.duration(now-lastAdvance)) 전") }
        if update.total > 0 && update.current >= update.total { return AppL10n.text("pd35555deacbb", source: "경과 \(elapsed) · 다음 단계 준비 중") }
        guard let remaining=remaining(at:now) else { return AppL10n.text("pbcb0ddc96f15", source: "경과 \(elapsed) · 남은 시간 계산 중") }
        let points=window(at:now)
        let rates=zip(points,points.dropFirst()).compactMap { a,b -> Double? in
            let value=(b.amount-a.amount)/max(0.001,b.time-a.time)
            return value > 0 ? value : nil
        }
        let low=(total-done)/(rates.max() ?? 1), high=(total-done)/(rates.min() ?? 1)
        if high > low * 3 { return AppL10n.text("p59dc0a59440e", source: "경과 \(elapsed) · 처리 속도가 변동되어 예상 시간을 계산 중입니다") }
        let range = rates.count > 1 && high > low*1.25 ? "\(Self.duration(low))–\(Self.duration(high))" : Self.duration(remaining)
        return AppL10n.text("p8cbef856b4ec", source: "경과 \(elapsed) · 이 단계 약 \(range) 남음")
    }
    var stageLabel: String {
        let stage: Int
        if update.phase.contains("listing") { stage=1 }
        else if update.phase == "hashing" { stage=2 }
        else if update.phase == "exact" { stage=3 }
        else if update.phase.contains("validation") { stage=4 }
        else { return update.title }
        return "\(stage)/4 · \(update.title)"
    }
    var counts: String {
        let count=update.total > 0 ? AppL10n.text("pfb873eb164c4", source: "\(update.current.formatted()) / \(update.total.formatted())개") : AppL10n.text("p841b3f334cc8", source: "\(update.current.formatted())개 확인")
        guard update.totalBytes > 0 else {
            return update.bytesRead > 0 ? AppL10n.text("p55211068b243", source: "\(count) · 읽은 데이터 \(ByteCountFormatter.string(fromByteCount:update.bytesRead,countStyle:.file))") : count
        }
        return "\(count) · \(ByteCountFormatter.string(fromByteCount:update.bytesRead,countStyle:.file)) / \(ByteCountFormatter.string(fromByteCount:update.totalBytes,countStyle:.file))"
    }
    static func duration(_ seconds: TimeInterval) -> String {
        let minutes=max(1,Int(ceil(seconds/60)))
        if seconds < 60 { return AppL10n.text("pe11684db042f", source: "1분 미만") }
        if minutes < 60 { return AppL10n.text("p00b87596b54a", source: "\(minutes)분") }
        return AppL10n.text("p7c5a61c3086d", source: "\(minutes/60)시간 \(minutes%60)분")
    }
}

/// Updates originate on one synchronous scan task. Bound UI callbacks even for
/// huge files, while delivering phase transitions and phase completion at once.
final class OrganizationProgressReporter {
    private let callback: @Sendable (OrganizationScanUpdate) -> Void
    private var lastPhase = ""
    private var lastTime: TimeInterval = -.infinity
    private var phaseStarted=ProcessInfo.processInfo.systemUptime
    private let recorder=OrganizationPerformance.recorder
    init(_ callback: @escaping @Sendable (OrganizationScanUpdate) -> Void) { self.callback = callback }
    func report(_ update: OrganizationScanUpdate, force: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        guard force || update.phase != lastPhase || now - lastTime >= 0.25 else { return }
        if update.phase != lastPhase {
            if !lastPhase.isEmpty { recorder.record("stage."+lastPhase,seconds:now-phaseStarted,force:true) }
            phaseStarted=now
        }
        lastPhase = update.phase; lastTime = now
        callback(update)
    }
    deinit { if !lastPhase.isEmpty { recorder.record("stage."+lastPhase,seconds:ProcessInfo.processInfo.systemUptime-phaseStarted,force:true) } }
}
