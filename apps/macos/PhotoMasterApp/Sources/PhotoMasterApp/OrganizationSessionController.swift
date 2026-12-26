import PhotoMasterLocalization
import Foundation
import Combine
import CryptoKit

/// The ordinary-folder workflow owns its task, evidence, review and receipts.
/// The historical app model only supplies folder selection and shared busy status.
@MainActor final class OrganizationSessionController: ObservableObject {
    @Published private var currentPlan: PhotoOrganizationPlan?
    var plan: PhotoOrganizationPlan? {
        get { currentPlan }
        set { install(newValue) }
    }
    private struct PreparedReview: Sendable {
        let index: OrganizationSearchIndex
        let actions: OrganizationActions
        let requested: TimeInterval
    }
    private func install(_ plan: PhotoOrganizationPlan?, prepared: PreparedReview? = nil) {
        currentPlan=plan
        if let plan {
            var counts=Array(repeating:0,count:plan.roots.count)
            for file in plan.files where counts.indices.contains(file.root) { counts[file.root]+=1 }
            scannedFileCounts=counts; scannedRoots=plan.roots; showingResults=true
        }
        updatePreviewSession()
        if let prepared {
            searchWork?.cancel(); searchWork=nil; searchRevision+=1
            selectionTask?.cancel(); selectionTask=nil; selectionWork?.cancel(); selectionWork=nil
            generation+=1
            searchIndex=prepared.index
            publishActions(.success(prepared.actions),requested:prepared.requested)
        } else {
            scheduleSearchIndex(); scheduleActions()
        }
    }
    @Published private(set) var scannedFileCounts:[Int]?
    @Published private(set) var scannedRoots:[URL]=[]
    @Published private(set) var showingResults=false
    func returnToStart() {
        guard !busy else { return }
        refreshID=UUID(); plan=nil; showingResults=false
    }
    @Published private(set) var searchIndex:OrganizationSearchIndex?
    @Published var progress: OrganizationScanProgress?
    @Published var message = OrganizationInputLanguage.current[.inputHint]
    @Published var review = OrganizationReviewState() { didSet { guard review != oldValue else { return }; scheduleActions(exactGroup:exactGroupEdit); persistReview() } }
    @Published private(set) var actionsSnapshot: OrganizationActionPlan?
    @Published private(set) var actionsPending = false
    @Published private(set) var actionError: String?
    @Published private(set) var savedSession: OrganizationSession?
    @Published private(set) var receipt: OrganizationOperationReceipt?
    @Published private(set) var visualAnalyzed = false
    @Published private(set) var busy = false
    @Published private(set) var pausing = false
    @Published private(set) var folderAccessDenied = false
    private let engineFactory: () throws -> EngineRunner
    private let support: () throws -> URL
    let helperOverride: URL?
    private let previewFallbackID=UUID()
    private var previewOwner:UUID?
    private func updatePreviewSession() {
        let next=plan == nil ? nil : session?.id ?? previewFallbackID
        if let previous=previewOwner,previous != next { Task { await ComparisonPreviewStore.shared.removeSession(previous) } }
        previewOwner=next
    }
    func previewRequest(_ file:OrganizationFile,plan:PhotoOrganizationPlan)->ComparisonPreviewRequest {
        .init(sessionID:previewOwner ?? previewFallbackID,root:plan.roots[file.root],rootIdentity:plan.rootIDs[file.root],file:file,
              helper:Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/PhotoMasterPreviewHelper.app/Contents/MacOS/PhotoMasterPreviewHelper"))
    }
    private var store: OrganizationSessionStore?
    private var session: OrganizationSession?
    private var scanTask: Task<PhotoOrganizationPlan, Error>?
    private var inventoryTask:Task<String,Error>?
    private var applyTask: Task<OrganizationOperationReceipt, Error>?
    private var engine: EngineRunner?
    private var generation = 0
    private var cacheGeneration = -1
    private var cache: OrganizationActions?
    private var exactGroupEdit:(id:String,requested:TimeInterval,previousKeeper:String?)?
    private var selectionTask: Task<Void, Never>?
    private var selectionWork:Task<Result<OrganizationActions,Error>,Never>?
    private var searchWork:Task<OrganizationSearchIndex,Error>?
    private var searchRevision=0
    private var saveTask: Task<Void, Never>?
    private var rootsKey = ""
    private var runID:UUID?
    private var refreshID=UUID()
    private var rootLocks: OrganizationRootLocks?

    init(engineFactory: @escaping () throws -> EngineRunner, support: @escaping () throws -> URL, helper: URL?) {
        self.engineFactory=engineFactory; self.support=support; helperOverride=helper
        // Avoid creating a database just by launching the application.
        if let base = try? support(), FileManager.default.fileExists(atPath:base.appendingPathComponent(OrganizationFolderPolicy.directoryName + "/organization.sqlite").path) {
            do { _ = try openStore(roots:[]) } catch { message = error.localizedDescription }
        }
    }
    @Published private(set) var protectedRoots: [URL] = []
    @Published private(set) var archiveURL: URL?
    @Published private(set) var readOnlyRoots: Set<Int> = []
    private var policy = OrganizationFolderPolicy()
    private var activeOrigin: URL?
    private var policyLease: OrganizationPolicyLease?
    private var reviewSaveFailed = false

    private func publishPolicy(_ value: OrganizationFolderPolicy) {
        policy = value
        protectedRoots = value.paths
        archiveURL = value.archive?.resolved
    }

    private func rememberOrigin(_ url: URL) throws {
        let location = url.standardizedFileURL.resolvingSymlinksInPath()
        let store = try openStore(roots:[location])
        let value = try store.changePolicy { value in
            if !value.origins.contains(where: { $0.matches(location) && $0.bookmark != nil }) {
                value.origins.removeAll { $0.matches(location) }
                value.origins.append(try OrganizationFolderReference(location))
                value.revision = UUID()
            }
            if let archive = value.archive, value.protects(archive.resolved) { value.archive = nil }
        }
        activeOrigin = location
        publishPolicy(value)
    }

    func protectOrigin(_ url: URL) throws {
        guard !busy else { throw OrganizationFolderPolicy.invalid }
        try rememberOrigin(url)
        if plan != nil { returnToStart() }
    }

    func unprotect(_ url: URL, current: URL?) throws {
        guard !busy else { throw OrganizationFolderPolicy.invalid }
        let store = try openStore(roots:[url])
        let value = try store.changePolicy { value in
            let current = current ?? activeOrigin
            // A disconnected drive and its replacement can share one path.
            // Only release the unique connected identity selected by the user.
            let matching = value.origins.indices.filter {
                value.origins[$0].resolved.standardizedFileURL.path == url.standardizedFileURL.path
                    && value.origins[$0].matches(url)
            }
            guard matching.count == 1, let index = matching.first else { throw OrganizationFolderPolicy.invalid }
            if let current {
                guard !value.origins[index].matches(current),
                      current.standardizedFileURL.path != url.standardizedFileURL.path else {
                    throw OrganizationFolderPolicy.invalid
                }
            }
            value.origins.remove(at:index)
            value.revision = UUID()
        }
        publishPolicy(value)
        if plan != nil { returnToStart() }
    }

    func setArchive(_ url: URL?) throws {
        guard !busy else { throw OrganizationFolderPolicy.invalid }
        let roots = plan?.roots ?? []
        let store = try openStore(roots:roots + [url].compactMap { $0 })
        let value = try store.changePolicy { value in
            value.archive = try url.map { try OrganizationFolderReference($0) }
            if url != nil { _ = try value.checkedArchive(for:roots,directory:store.directory) }
        }
        publishPolicy(value)
    }

    private func acquirePolicy(_ store: OrganizationSessionStore) throws -> OrganizationFolderPolicy {
        policyLease = try OrganizationPolicyLease(directory:store.directory)
        let current = try store.folderPolicy()
        guard current.revision == policy.revision, current.archive?.identity == policy.archive?.identity,
              current.archive?.volume == policy.archive?.volume else {
            publishPolicy(current)
            throw OrganizationFolderPolicy.invalid
        }
        return current
    }

    private func openStore(roots: [URL]) throws -> OrganizationSessionStore {
        let location = try support().appendingPathComponent(OrganizationFolderPolicy.directoryName,isDirectory:true)
        guard !OrganizationArchive.overlaps(location,roots),
              !OrganizationArchive.overlaps(location.deletingLastPathComponent().appendingPathComponent("Organization"),roots) else {
            throw OrganizationError.message(AppL10n.text("pd55914cd23f5", source: "검사 기록 저장 위치와 O·T가 겹칩니다. 사진 폴더를 선택하세요."))
        }
        if let store { return store }
        let value = try OrganizationSessionStore.personal(directory:location)
        publishPolicy(try value.folderPolicy())
        store=value
        return value
    }

    func canSelect(_ group: OrganizationGroup) -> Bool {
        guard group.files.contains(where: { !readOnlyRoots.contains($0.root) && $0.id != (review.keepers[group.id] ?? group.keeper.id) }) else { return false }
        return readOnlyRoots.isEmpty || group.containsOrigin || review.confirmedKeepers?[group.id] != nil
    }

    func updateRetainedCopy(_ file: OrganizationFile, retained: Bool) {
        guard !busy, !readOnlyRoots.contains(file.root), let plan,
              let group = searchIndex?.group(file.digest,plan:plan), group.files.contains(file),
              review.selectedGroups.contains(group.id), group.containsOrigin else { return }
        var next = review
        var retainedCopies = next.retainedCopies ?? []
        if retained { retainedCopies.insert(file.id) } else { retainedCopies.remove(file.id) }
        next.retainedCopies = retainedCopies
        review = next
    }
    var revision: Int { generation }
    func updateExactGroup(_ id:String,selected:Bool) {
        guard !busy,let plan,review.selectedGroups.contains(id) != selected,
              let group=searchIndex?.group(id,plan:plan) ?? plan.groups.first(where:{ $0.id == id }),
              !selected || canSelect(group) else { return }
        exactGroupEdit=(id,ProcessInfo.processInfo.systemUptime,nil)
        defer { exactGroupEdit=nil }
        var next=review
        if selected { next.selectedGroups.insert(id) } else { next.selectedGroups.remove(id) }
        if !group.containsOrigin {
            var approvals = next.comparisonApprovals ?? [:]
            approvals[id] = selected ? next.confirmedKeepers?[id] : nil
            next.comparisonApprovals = approvals
        }
        review=next
    }
    func updateExactKeeper(_ id:String,keeper:String) {
        guard !busy,let plan,
              let group=searchIndex?.group(id,plan:plan) ?? plan.groups.first(where:{ $0.id == id }),
              group.files.contains(where:{ $0.id == keeper }) else { return }
        let previous=review.keepers[id] ?? group.keeper.id
        guard readOnlyRoots.isEmpty || !group.containsOrigin,
              previous != keeper || (!readOnlyRoots.isEmpty && review.confirmedKeepers?[id] == nil) else { return }
        exactGroupEdit=(id,ProcessInfo.processInfo.systemUptime,previous)
        defer { exactGroupEdit=nil }
        var next=review
        next.keepers[id]=keeper
        if !readOnlyRoots.isEmpty {
            var confirmed = next.confirmedKeepers ?? [:]
            confirmed[id] = keeper
            next.confirmedKeepers = confirmed
            next.comparisonApprovals?[id] = nil
            if next.selectedGroups.contains(id) {
                next.selectedGroups.remove(id)
                exactGroupEdit = (id,ProcessInfo.processInfo.systemUptime,nil)
            }
        }
        review=next
    }
    /// One publication/checkpoint for the keeper and approval together.
    func updateCandidate(_ id: String, keeper: String, treatAsCopy: Bool, previewsReady: Bool) {
        guard !busy, let pair=plan?.candidates.first(where:{ $0.id == id }),
              keeper == pair.keeper.id || keeper == pair.duplicate.id else { return }
        if treatAsCopy, let plan {
            let other = keeper == pair.keeper.id ? pair.duplicate : pair.keeper
            let source = plan.comparisonFile(other,review:review,index:searchIndex)
            guard !readOnlyRoots.contains(source.root),
                  readOnlyRoots.isEmpty || (searchIndex?.group(source.digest,plan:plan)?.files.count ?? 0) == 1 else { return }
        }
        guard !treatAsCopy || previewsReady ||
            (review.selectedCandidates.contains(id) && (review.candidateKeepers[id] ?? pair.keeper.id) == keeper) else { return }
        guard (review.candidateKeepers[id] ?? pair.keeper.id) != keeper || review.selectedCandidates.contains(id) != treatAsCopy else { return }
        var next=review
        next.candidateKeepers[id]=keeper
        if treatAsCopy { next.selectedCandidates.insert(id) }
        else { next.selectedCandidates.remove(id) }
        review=next
    }
    var actions: OrganizationActions? {
        guard let plan else { return nil }
        if cacheGeneration != generation {
            cache=try? plan.reviewedActions(review,index:searchIndex,readOnly:readOnlyRoots)
            cacheGeneration=generation
        }
        return cache
    }
    private func scheduleActions(exactGroup:(id:String,requested:TimeInterval,previousKeeper:String?)?=nil) {
        let previous=exactGroup != nil && !actionsPending && cacheGeneration == generation ? cache : nil
        generation += 1; cacheGeneration = -1; selectionTask?.cancel(); selectionWork?.cancel()
        guard let plan else { cache=nil; actionsSnapshot=nil; actionsPending=false; actionError=nil; return }
        let revision=generation, selection=review,requested=exactGroup?.requested ?? ProcessInfo.processInfo.systemUptime
        let indexTask=searchWork,readyIndex=searchIndex,recorder=OrganizationPerformance.recorder
        let readOnly = readOnlyRoots
        let incremental = readOnly.count <= 1 && selection.retainedCopies?.isEmpty != false
        // Choosing a keeper for an unapproved group changes no edges.
        if let edit=exactGroup, edit.previousKeeper != nil, let previous,
           !selection.selectedGroups.contains(edit.id), selection.selectedCandidates.isEmpty {
            selectionTask=nil; selectionWork=nil
            publishActions(.success(previous),requested:requested)
            return
        }
        // Publish a validated sparse edit in the same turn as its selection.
        // An unchecked group can require expanding the full graph, so it
        // always stays on the worker, as do conflicts and pending edits.
        if incremental,let edit=exactGroup,let old=edit.previousKeeper,let previous,let readyIndex,
           previous.supportsInlineKeeperChange,selection.selectedGroups.contains(edit.id),
           let updated=try? OrganizationPerformance.measure("actions.compute", {
               try plan.updatingExactKeeper(edit.id,from:old,review:selection,previous:previous,index:readyIndex)
           }) {
            selectionTask=nil; selectionWork=nil
            publishActions(.success(updated),requested:requested)
            return
        }
        actionsPending=true
        selectionTask=Task { [weak self] in
            // Coalesce edits that need a fresh graph. A settled keeper edit
            // can start immediately and still has the generation checks below.
            if previous == nil || exactGroup?.previousKeeper == nil {
                do { try await Task.sleep(for:.milliseconds(10)) } catch { return }
            }
            guard !Task.isCancelled,let self,self.generation == revision else { return }
            let index: OrganizationSearchIndex?
            if let readyIndex { index=readyIndex } else { index=try? await indexTask?.value }
            guard !Task.isCancelled,self.generation == revision else { return }
            let work=Task.detached(priority:.userInitiated) { () -> Result<OrganizationActions,Error> in
                OrganizationPerformance.$recorder.withValue(recorder) {
                    Result { try OrganizationPerformance.measure("actions.compute") {
                        if incremental,let edit=exactGroup,let previous,let index {
                            if let keeper=edit.previousKeeper {
                                if let updated=try plan.updatingExactKeeper(edit.id,from:keeper,
                                    review:selection,previous:previous,index:index) { return updated }
                            } else if let updated=try plan.updatingExactGroup(edit.id,selected:selection.selectedGroups.contains(edit.id),
                                review:selection,previous:previous,index:index) { return updated }
                        }
                        return try plan.reviewedActions(selection,index:index,readOnly:readOnly)
                    } }
                }
            }
            self.selectionWork=work
            let result=await work.value
            guard !Task.isCancelled,self.generation == revision else { return }
            self.selectionWork=nil
            self.publishActions(result,requested:requested)
        }
    }
    private func publishActions(_ result: Result<OrganizationActions,Error>,requested:TimeInterval) {
        switch result {
        case .success(let value):
            actionsSnapshot=value; actionError=nil; cache=value; cacheGeneration=generation
        case .failure(let error):
            actionsSnapshot=nil; cache=nil; cacheGeneration = -1; actionError=error.localizedDescription
        }
        actionsPending=false
        OrganizationPerformance.recorder.record("ui.actions.publish",
            seconds:ProcessInfo.processInfo.systemUptime-requested,force:true)
    }
    private func scheduleSearchIndex() {
        searchWork?.cancel(); searchIndex=nil; searchRevision+=1
        guard let plan else { return }
        let revision=searchRevision
        let work=Task.detached(priority:.utility) { try OrganizationSearchIndex(plan:plan) }; searchWork=work
        Task { [weak self] in
            guard let value=try? await work.value,let self,self.searchRevision == revision else { return }
            self.searchIndex=value
        }
    }
    private func persistReview() {
        guard var session, session.state == .ready, let store else { return }
        session.review=review; session.plan=nil; self.session=session
        let prior=saveTask, snapshot=session
        saveTask=Task {
            await prior?.value
            do { try await Task.detached { try store.save(snapshot) }.value; reviewSaveFailed=false }
            catch { reviewSaveFailed=true; message=AppL10n.text("p275cde509a26", source: "선택을 저장하지 못했습니다. 실행하기 전에 다시 확인하세요.") }
        }
    }
    func refreshSaved(roots: [URL]) {
        guard !busy else { return }
        guard !roots.isEmpty else {
            refreshID = UUID()
            savedSession = nil
            receipt = nil
            folderAccessDenied = false
            return
        }
        folderAccessDenied=false
        rootsKey=OrganizationSessionStore.key(roots); let key=rootsKey
        let ticket=UUID(); refreshID=ticket; savedSession=nil; receipt=nil
        Task {
            do {
                let store=try openStore(roots:roots)
                let result=try await Task.detached { (try store.latest(roots:roots),try store.latestReceipt(roots:roots)) }.value
                guard key == rootsKey, refreshID == ticket, !busy else { return }
                savedSession=result.0; receipt=result.1.map(policy.reconnect)
            } catch { guard key == rootsKey, refreshID == ticket else { return }; message=error.localizedDescription }
        }
    }
    func pause() {
        guard busy else { return }
        pausing=true; message=AppL10n.text("pa53d738a604d", source: "중지 중 · 완료한 파일의 검사 기록을 저장합니다…")
        scanTask?.cancel(); inventoryTask?.cancel(); applyTask?.cancel(); engine?.cancel()
    }
    func scan(roots selected: [URL], resume: Bool = false, protectTakeoutMetadata: Bool = false) async {
        guard !busy else { return }
        busy=true; pausing=false; plan=nil; visualAnalyzed=false; folderAccessDenied=false
        let token=UUID(); runID=token
        let roots=selected.map { $0.standardizedFileURL.resolvingSymlinksInPath() }
        rootsKey=OrganizationSessionStore.key(roots)
        let started=ProcessInfo.processInfo.systemUptime
        progress = .init(update:.init(phase:"listing",title:AppL10n.text("pc0029a087e59", source: "파일 목록 확인"),current:0,total:0),started:started,phaseStarted:started)
        message=AppL10n.text("pa8bd18ffc13b", source: "완전히 같은 파일을 검사하고 있습니다…")
        let scopes=roots.map { $0.startAccessingSecurityScopedResource() }
        var writer: OrganizationCheckpointWriter?
        defer {
            for (url,access) in zip(roots,scopes) where access { url.stopAccessingSecurityScopedResource() }
            busy=false; pausing=false; runID=nil; progress=nil; scanTask=nil; rootLocks=nil
        }
        do {
            try PhotoFolderOrganizer.validateRoots(roots)
            try rememberOrigin(roots[0])
            let readOnly = policy.readOnlyIndices(roots)
            readOnlyRoots = readOnly
            if let archiveURL, OrganizationArchive.overlaps(archiveURL,roots) { throw OrganizationArchive.separate }
            let store=try openStore(roots:roots)
            await saveTask?.value
            var record=try OrganizationSession(roots:roots)
            var previous: [OrganizationFile]=[]
            var oldPlan: PhotoOrganizationPlan?
            var rebuildsLegacyReview=false
            if resume, let saved=try store.latest(roots:roots) {
                guard try saved.accepts(roots) else { throw OrganizationError.message(AppL10n.text("p7e8bde628fef", source: "저장한 폴더의 식별 정보가 다릅니다. 기존 기록은 보존되며 새 검사가 필요합니다.")) }
                record=saved
                record.roots=roots; record.rootIDs=try roots.map { try OrganizationRoot($0).identity }
                let currentIDs=record.rootIDs
                previous=try await Task.detached {
                    try store.files(sessionID:saved.id).map { file in
                        guard currentIDs.indices.contains(file.root) else { throw OrganizationError.message(AppL10n.text("pd0da9f471479", source: "검사 파일의 폴더 정보가 불완전합니다. 새로 검사하세요.")) }
                        return file.rebased(device:currentIDs[file.root].device)
                    }
                }.value
                let stored=try await Task.detached { try store.plan(sessionID:saved.id) }.value
                oldPlan=stored.value; rebuildsLegacyReview=stored.rebuildsLegacyReview
            }
            rootLocks=try OrganizationRootLocks(session:record,directory:store.directory.appendingPathComponent("locks"))
            record.state = .scanning; record.plan=nil
            session=record; try store.save(record)
            let sink=OrganizationCheckpointWriter(store:store,session:record); writer=sink
            let id=record.id
            let updates: @Sendable (OrganizationScanUpdate)->Void = { [weak self] update in
                do { try sink.phase(update.phase) } catch { sink.fail(error) }
                Task { @MainActor [weak self] in guard let self, self.session?.id == id, self.runID == token, self.busy else { return }
                    self.progress?.receive(update,at:ProcessInfo.processInfo.systemUptime)
                }
            }
            let task=Task.detached(priority:.userInitiated) {
                try PhotoFolderOrganizer.scan(roots:roots,progress:updates,resume:previous,
                    checkpoint:{ try sink.record($0) },onIssue:{ try sink.issue($0) })
            }
            scanTask=task
            var result=try await task.value
            try sink.flush(state:.ready)
            // Restore evidence only for byte-identical files and the same group
            // membership. New/changed evidence never inherits an approval.
            let currentFiles=Dictionary(uniqueKeysWithValues:result.files.map { ($0.id,$0) })
            let unchanged=Set(previous.filter { currentFiles[$0.id] == $0 }.map(\.id))
            if let oldPlan, record.visualAnalyzed {
                result.candidates=oldPlan.candidates.filter { unchanged.contains($0.keeper.id) && unchanged.contains($0.duplicate.id) }
                result.issues += oldPlan.issues.filter { $0.kind != .readFailed && unchanged.contains("\($0.root):\($0.path)") }
                visualAnalyzed=true
            }
            var selection=OrganizationReviewState()
            let exactGroups = result.duplicateGroups
            selection.selectedGroups = Set(exactGroups.compactMap { group in
                guard group.containsOrigin, group.files.contains(where: { !readOnly.contains($0.root) }),
                      !(protectTakeoutMetadata && group.files.contains { $0.path.lowercased().hasSuffix(".json") }) else { return nil }
                return group.id
            })
            if resume, let oldPlan {
                let oldGroups=Dictionary(uniqueKeysWithValues:oldPlan.groups.map { ($0.id,Set($0.files.map(\.id))) })
                let stable=Set(result.groups.filter { oldGroups[$0.id] == Set($0.files.map(\.id)) && $0.files.allSatisfy { unchanged.contains($0.id) } }.map(\.id))
                for group in stable where !record.review.selectedGroups.contains(group) { selection.selectedGroups.remove(group) }
                if record.protectionRevision == policy.revision {
                    let prior = record.review
                    for group in exactGroups where stable.contains(group.id) && !group.containsOrigin {
                        guard let chosen = prior.confirmedKeepers?[group.id], chosen == prior.keepers[group.id],
                              group.files.contains(where: { $0.id == chosen }) else { continue }
                        selection.keepers[group.id] = chosen
                        if selection.confirmedKeepers == nil { selection.confirmedKeepers = [:] }
                        selection.confirmedKeepers?[group.id] = chosen
                        if prior.comparisonApprovals?[group.id] == chosen && prior.selectedGroups.contains(group.id) {
                            if selection.comparisonApprovals == nil { selection.comparisonApprovals = [:] }
                            selection.comparisonApprovals?[group.id] = chosen
                            selection.selectedGroups.insert(group.id)
                        }
                    }
                    selection.retainedCopies = prior.retainedCopies?.intersection(unchanged)
                    let validCandidates=Set(result.candidates.filter { stable.contains($0.keeper.digest) && stable.contains($0.duplicate.digest) }.map(\.id))
                    selection.selectedCandidates=prior.selectedCandidates.intersection(validCandidates)
                    selection.candidateKeepers=prior.candidateKeepers.filter { validCandidates.contains($0.key) }
                }
            }
            record.protectionRevision = policy.revision
            reviewSaveFailed = false
            record.state = .ready; record.phase="complete"; record.plan=result; record.review=selection
            record.visualAnalyzed=visualAnalyzed
            let readyRecord=record
            // Build from the same immutable selection that is being saved. A
            // first click must never cancel the initial index or action graph.
            let recorder=OrganizationPerformance.recorder
            let preparation=Task.detached(priority:.userInitiated) { [result,selection] in
                try OrganizationPerformance.$recorder.withValue(recorder) {
                    let requested=ProcessInfo.processInfo.systemUptime
                    let index=try OrganizationSearchIndex(plan:result)
                    let actions=try OrganizationPerformance.measure("actions.compute") {
                        try result.reviewedActions(selection,index:index,readOnly:readOnly)
                    }
                    return PreparedReview(index:index,actions:actions,requested:requested)
                }
            }
            defer { preparation.cancel() }
            try await Task.detached { try store.save(readyRecord) }.value
            // Keep the normal error/approval recovery path for conflicting reviews.
            let prepared=try? await preparation.value
            guard !pausing,runID==token,!Task.isCancelled else { throw CancellationError() }
            // The ready record already contains this selection. Keep the
            // controller in its scanning state until after review.didSet so
            // the first frame does not schedule a duplicate database write.
            review=selection
            session=record
            install(result,prepared:prepared); savedSession=record
            var scanNotice = AppL10n.text("p49a19bf50bed", source: "동일 파일 검사를 마쳤습니다. 남길 파일을 확인한 뒤 정리하세요.")
            if rebuildsLegacyReview {
                scanNotice = AppL10n.text("p_legacy_session_resume", source: "이전 버전 앱에서 저장된 세션이 감지되어 검토 상태를 안전하게 새로 구성했습니다.") + " " + scanNotice
            }
            message=scanNotice
            let failedReads=result.issues.filter { $0.kind == .readFailed }.count
            if failedReads > 0 { message += AppL10n.text("p65628f0d12e3", source: " 읽지 못한 파일 \(failedReads)개는 처리에서 제외합니다.") }
            if let notice = OrganizationLibraryNotice.make(filesCount: result.files.count, skippedLibraries: result.skippedLibraries, issueCount: result.issues.count) {
                message = notice.blocksEmptyResults ? notice.title : message + " " + notice.title
            } else if result.files.isEmpty && result.issues.isEmpty { message = AppL10n.text("p382044d4747f", source: "검사할 일반 파일이 없습니다.") }
            NSLog("PhotoMaster organization scan complete: files=%d reused=%d issues=%d elapsed=%.3f",result.files.count,result.reusedFileCount,result.issues.count,ProcessInfo.processInfo.systemUptime-started)
        } catch {
            folderAccessDenied=(error as? OrganizationError)?.isFolderAccessDenied == true
            let paused=pausing || error is CancellationError
            var checkpointFailed=false
            do { try writer?.flush(state:paused ? .paused : .failed) }
            catch { checkpointFailed=true; message=AppL10n.text("p7067d5f7f75f", source: "검사 기록 저장 실패: \(error.localizedDescription)") }
            if !checkpointFailed { message=paused ? AppL10n.text("pa1e9be633f2c", source: "검사를 일시정지했습니다. 이어하기로 계속할 수 있습니다.") : error.localizedDescription }
            if let store { savedSession=try? store.latest(roots:roots) }
        }
    }
    func analyzeVisual() async {
        guard !busy, let original=plan, var record=session else { return }
        busy=true; pausing=false; message=AppL10n.text("pc65d28f68cc5", source: "비슷한 사진을 추가로 찾고 있습니다…")
        let token=UUID(); runID=token
        let started=ProcessInfo.processInfo.systemUptime
        progress = .init(update:.init(phase:"visual",title:AppL10n.text("pef392c3d76b2", source: "사진 분석"),current:0,total:original.files.count),started:started,phaseStarted:started)
        let scopes=original.roots.map { $0.startAccessingSecurityScopedResource() }
        var inventoryURL:URL?
        defer {
            for (url,access) in zip(original.roots,scopes) where access { url.stopAccessingSecurityScopedResource() }
            if let inventoryURL { try? FileManager.default.removeItem(at:inventoryURL) }
            busy=false; pausing=false; runID=nil; progress=nil; engine=nil; scanTask=nil; inventoryTask=nil; rootLocks=nil
        }
        do {
            let store=try openStore(roots:original.roots)
            rootLocks=try OrganizationRootLocks(session:record,directory:store.directory.appendingPathComponent("locks"))
            let path=store.directory.appendingPathComponent("visual-\(UUID()).json")
            let inventory=OrganizationVisualInventory(sessionID:record.id,plan:original)
            let writeTask=Task.detached { try inventory.write(to:path) };inventoryTask=writeTask
            let checksum=try await writeTask.value
            // Only clean up a path whose exclusive creation succeeded. A
            // pre-existing output rejected by O_EXCL belongs to someone else.
            inventoryURL=path
            inventoryTask=nil
            guard !pausing else { throw CancellationError() }
            let helper=helperOverride ?? Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/PhotoMasterComparisonHelper.app/Contents/MacOS/PhotoMasterComparisonHelper")
            guard FileManager.default.isExecutableFile(atPath:helper.path) else { throw OrganizationError.message(AppL10n.text("pfe66f463274d", source: "사진 분석기를 찾을 수 없습니다. 정확 검사 결과는 유지됩니다.")) }
            let runner=try engineFactory(); engine=runner
            let accumulator=OrganizationVisualAccumulator(sessionID:record.id,files:original.files.count)
            let arguments=["organize-visual","--inventory",path.path,"--inventory-sha256",checksum,
                           "--helper",helper.path,"--cache",store.directory.appendingPathComponent("visual-cache").path]
            _ = try await runner.run(arguments,onProgress:{ [weak self] event in
                Task { @MainActor [weak self] in guard let self,self.busy,self.runID == token else { return }
                    self.progress?.receive(.init(phase:"visual-"+event.phase,title:AppL10n.text("p53a9aae34f91", source: "추가 사진 분석 · \(event.localizedPhase)"),current:event.current,total:event.total),at:ProcessInfo.processInfo.systemUptime)
                }
            },onRecord:accumulator.append)
            let result=try accumulator.finish(plan:original)
            let validation=Task.detached(priority:.userInitiated) { [weak self] in
                try PhotoFolderOrganizer.validate(result,progress:{ [weak self] update in
                    Task { @MainActor [weak self] in guard let self,self.busy,self.runID == token else { return }
                        self.progress?.receive(update,at:ProcessInfo.processInfo.systemUptime)
                    }
                },phase:"visual-validation")
                return result
            }
            scanTask=validation
            let validated=try await validation.value
            guard !pausing else { throw CancellationError() }
            record.plan=validated; record.visualAnalyzed=true; record.review=review; record.state = .ready
            let completedRecord=record
            try await Task.detached { try store.save(completedRecord) }.value
            session=record; savedSession=record; plan=validated; visualAnalyzed=true
            message=AppL10n.text("pbdc97c8c6836", source: "유사 후보 \(validated.candidates.count)쌍을 찾았습니다. 직접 확인한 사본만 처리하세요.")
            NSLog("PhotoMaster visual complete: decoded=%d cacheHits=%d sourceHashReads=0 elapsed=%.3f",accumulator.decoded,accumulator.cacheHits,ProcessInfo.processInfo.systemUptime-started)
        } catch {
            message=pausing || error is CancellationError ? AppL10n.text("p3d74b40c1bb8", source: "추가 사진 분석을 중단했습니다. 정확 검사 결과는 유지됩니다.") : AppL10n.text("p167ba61e34fe", source: "추가 사진 분석 실패: \(error.localizedDescription). 정확 검사 결과는 유지됩니다.")
        }
    }
    func perform(_ disposition: DuplicateDisposition,trashEmptyFolders:Bool=false) async {
        guard !busy else { return }
        busy=true; pausing=false; folderAccessDenied=false
        let token=UUID(); runID=token
        defer { busy=false; pausing=false; runID=nil; progress=nil; applyTask=nil; rootLocks=nil; policyLease=nil }
        let revision=generation
        await selectionTask?.value
        guard !pausing,runID == token,!Task.isCancelled,revision == generation,!actionsPending,actionError == nil,let plan,let actions=actionsSnapshot else { return }
        let started=ProcessInfo.processInfo.systemUptime
        progress = .init(update:.init(phase:"apply",title:AppL10n.text("p1162b0015ced", source: "처리 전 파일 확인"),current:0,total:actions.duplicateCount),started:started,phaseStarted:started)
        let scopes=plan.roots.map { $0.startAccessingSecurityScopedResource() }
        defer {
            for (url,access) in zip(plan.roots,scopes) where access { url.stopAccessingSecurityScopedResource() }
        }
        do {
            guard let record=session, plan.roots.count > 1, actions.duplicateCount > 0,
                  record.roots == plan.roots, record.review == review else { throw OrganizationFolderPolicy.invalid }
            let store=try openStore(roots:plan.roots)
            await saveTask?.value
            guard !pausing,runID == token else { throw CancellationError() }
            try Task.checkCancellation()
            let current = try acquirePolicy(store)
            guard !reviewSaveFailed, record.protectionRevision == current.revision,
                  readOnlyRoots == current.readOnlyIndices(plan.roots) else { throw OrganizationFolderPolicy.invalid }
            let (archive, archiveID) = try current.checkedArchive(for:plan.roots,directory:store.directory)
            guard archive.standardizedFileURL.path == archiveURL?.standardizedFileURL.path else { throw OrganizationArchive.changed }
            let protected = current.restrictedPaths(in:plan.roots)
            let locks = try OrganizationSession(roots:plan.roots + [archive])
            rootLocks=try OrganizationRootLocks(session:locks,directory:store.directory.appendingPathComponent("locks"))
            try Task.checkCancellation()
            self.plan=nil; message=AppL10n.text("pa7cf1b702637", source: "파일 정리")
            let task=Task.detached(priority:.userInitiated) { [weak self] in
                try PhotoFolderOrganizer.applyTracked(plan,actions:actions,session:record,disposition:disposition,store:store,archive:archive,protectedRoots:protected,archiveID:archiveID,protectedIdentities:current.origins,trashEmptyFolders:trashEmptyFolders,
                    scanProgress:{ [weak self] update in
                        Task { @MainActor [weak self] in guard let self,self.busy,self.runID == token else { return }
                            self.progress?.receive(update,at:ProcessInfo.processInfo.systemUptime)
                        }
                    },progress:{ [weak self] current,total in
                        Task { @MainActor [weak self] in guard let self,self.busy,self.runID == token else { return }
                            self.progress?.receive(.init(phase:"apply",title:AppL10n.text("pa7cf1b702637", source: "파일 정리"),current:current,total:total),at:ProcessInfo.processInfo.systemUptime)
                        }
                    })
            }
            applyTask=task
            let completed=try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            receipt=completed
            message=AppL10n.text("duplicates.completed", source: "중복 사본 \(completed.moved)개를 정리했습니다.")
            var finished=record; finished.state = .applied; finished.plan=nil; try store.save(finished); session=finished; savedSession=nil
        } catch {
            folderAccessDenied=(error as? OrganizationError)?.isFolderAccessDenied == true
            if let store { receipt=try? store.latestReceipt(roots:plan.roots) }
            message=AppL10n.text("pa8499c20dbf4", source: "정리를 멈췄습니다. \(error.localizedDescription) 완료한 파일과 남은 파일은 작업 기록에서 확인하세요.")
        }
    }
    func recoverFolders() async {
        guard !busy,let receipt,receipt.hasPendingFolderRecovery else { return }
        busy=true; pausing=false
        let scopes=receipt.roots.map { $0.startAccessingSecurityScopedResource() }
        defer {
            for (url,access) in zip(receipt.roots,scopes) where access { url.stopAccessingSecurityScopedResource() }
            busy=false; pausing=false; applyTask=nil; rootLocks=nil; policyLease=nil
        }
        do {
            let store=try openStore(roots:receipt.roots)
            rootLocks=try OrganizationRootLocks(session:OrganizationSession(roots:receipt.roots),directory:store.directory.appendingPathComponent("locks"))
            plan=nil
            let current = try acquirePolicy(store)
            let protected = current.restrictedPaths(in:receipt.roots)
            let task=Task.detached { try PhotoFolderOrganizer.recoverFoldersTracked(receipt,store:store,protectedRoots:protected,protectedIdentities:current.origins) }
            applyTask=task
            let result=try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            self.receipt=result
            message=AppL10n.text("review.folderSummary",source:"빈 폴더 휴지통 이동 \(result.folderCleanup?.filter{$0.state == .trashed}.count ?? 0)개 · 보류·오류 \(result.folderCleanup?.filter{$0.state == .captured || $0.state == .failed}.count ?? 0)개")
        } catch { message=error.localizedDescription }
    }
    func restore(recoveryFolder: URL? = nil) async {
        guard !busy, let receipt,receipt.restorable else { return }
        busy=true; pausing=false; plan=nil
        let token=UUID(); runID=token
        let started=ProcessInfo.processInfo.systemUptime
        progress = .init(update:.init(phase:"restore",title:AppL10n.text("p1411d25fe5f0", source: "사본 복원"),current:0,total:receipt.entries.filter { $0.kind == .moved && $0.state != .restored }.count),started:started,phaseStarted:started)
        let scopes=receipt.roots.map { $0.startAccessingSecurityScopedResource() }
        defer {
            for (url,access) in zip(receipt.roots,scopes) where access { url.stopAccessingSecurityScopedResource() }
            busy=false; pausing=false; runID=nil; progress=nil; applyTask=nil; rootLocks=nil; policyLease=nil
        }
        do {
            let store=try openStore(roots:receipt.roots)
            let current = try acquirePolicy(store)
            let receipt = current.reconnect(receipt)
            if let recoveryFolder, current.protects(recoveryFolder) { throw OrganizationArchive.protected }
            let locations = receipt.roots + [receipt.archive,recoveryFolder].compactMap { $0 }
            let protected = current.restrictedPaths(in:locations)
            var unique = Set<OrganizationRootID>()
            let connected = locations.filter {
                guard let id = try? OrganizationRoot($0).identity else { return false }
                return unique.insert(id).inserted
            }
            let identity=try OrganizationSession(roots:connected)
            rootLocks=try OrganizationRootLocks(session:identity,directory:store.directory.appendingPathComponent("locks"))
            let task=Task.detached(priority:.userInitiated) { [weak self] in
                try PhotoFolderOrganizer.restoreTracked(receipt,store:store,protectedRoots:protected,recoveryFolder:recoveryFolder,protectedIdentities:current.origins,scanProgress:{ [weak self] update in
                    Task { @MainActor [weak self] in guard let self,self.busy,self.runID == token else { return }
                        self.progress?.receive(update,at:ProcessInfo.processInfo.systemUptime)
                    }
                }) { [weak self] current,total in
                    Task { @MainActor [weak self] in guard let self,self.busy,self.runID == token else { return }
                        self.progress?.receive(.init(phase:"restore",title:AppL10n.text("p1411d25fe5f0", source: "사본 복원"),current:current,total:total),at:ProcessInfo.processInfo.systemUptime)
                    }
                }
            }
            applyTask=task; let result=try await task.value; self.receipt=result
            if !result.restorable, !result.hasPendingFolderRecovery,
               let next = try await Task.detached(operation:{ try store.latestReceipt(roots:result.roots) }).value,
               next.id != result.id, next.restorable || next.hasPendingFolderRecovery {
                self.receipt = current.reconnect(next)
            }
            if result.entries.contains(where:{ $0.state == .waiting || $0.state == .copied }) {
                message = result.recoverySummary
            } else if result.entries.contains(where:{ $0.kind == .imported }) {
                message=AppL10n.text("p8b4d2b0e1528", source: "사본 \(result.entries.filter { $0.state == .restored }.count)개를 복원했습니다. \(result.failed)개는 충돌 또는 오류로 보류했습니다. O에 가져온 사진은 유지됩니다.")
            } else {
                message=AppL10n.text("duplicates.undoCompleted", source: "사본 \(result.entries.filter { $0.state == .restored }.count)개를 원래 위치로 돌렸습니다. 오류·충돌 \(result.failed)개.")
            }
        } catch {
            if let store { self.receipt=try? store.latestReceipt(roots:receipt.roots) }
            message=AppL10n.text("p95689cbc51b8", source: "복원을 멈췄습니다. \(error.localizedDescription) 보관한 사본과 기록은 유지됩니다.")
        }
    }

}

final class OrganizationCheckpointWriter: @unchecked Sendable {
    private let store: OrganizationSessionStore
    private let lock=NSRecursiveLock()
    private var session: OrganizationSession
    private var pending: [OrganizationFile]=[]
    private var last=ProcessInfo.processInfo.systemUptime
    private var failure: Error?
    private var headerDirty=true
    init(store:OrganizationSessionStore,session:OrganizationSession) { self.store=store; self.session=session }
    func fail(_ error:Error) { lock.lock(); defer { lock.unlock() }; failure=error }
    func record(_ file:OrganizationFile) throws {
        lock.lock(); defer { lock.unlock() }; if let failure { throw failure }
        pending.append(file)
        if pending.count >= 100 || ProcessInfo.processInfo.systemUptime-last >= 2 { try flush(state:.scanning) }
    }
    func issue(_ issue:OrganizationIssue) throws { lock.lock(); defer { lock.unlock() }; session.issues.append(issue);headerDirty=true }
    func phase(_ phase:String) throws {
        lock.lock(); defer { lock.unlock() }
        guard session.phase != phase || ((!pending.isEmpty || headerDirty) && ProcessInfo.processInfo.systemUptime-last >= 2) else { return }
        if session.phase != phase { session.phase=phase;headerDirty=true }
        try flush(state:.scanning)
    }
    func flush(state:OrganizationSession.State) throws {
        lock.lock(); defer { lock.unlock() }; if let failure { throw failure }
        if !pending.isEmpty { try store.checkpoint(pending,sessionID:session.id); pending=[] }
        if session.state != state { session.state=state;headerDirty=true }
        if headerDirty { try store.save(session);headerDirty=false }
        last=ProcessInfo.processInfo.systemUptime
    }
}
