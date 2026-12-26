import PhotoMasterLocalization
import AppKit
import Combine
import Foundation
import PhotoKitBridge

enum PhotoSource: String, CaseIterable {
    case folders, library, iCloud, googlePhotos

    var usesPhotoKit: Bool { self == .library || self == .iCloud }
}

/// Owns only the duplicate-review workflow. No storage enrollment, archive,
/// cloud credentials, replication or server work is performed at launch.
@MainActor
final class PhotoMasterModel: ObservableObject {
    @Published private(set) var comparisonFolders: [URL?] = [nil, nil]
    @Published private(set) var comparisonReconnectNeeded = [false, false]
    @Published private(set) var connectedTargetsOnly = false
    @Published private(set) var comparisonMessage = ""
    @Published private(set) var comparisonProgress: EngineProgress?
    @Published var working = false
    @Published var status = OrganizationInputLanguage.current[.inputHint]
    @Published var allowICloudDownload = false
    @Published private(set) var photoSource: PhotoSource = .folders
    @Published private(set) var googlePhotosFolder: URL?
    var libraryScanMode: Bool { photoSource.usesPhotoKit }
    var folderOrigin: URL? {
        switch photoSource {
        case .folders: comparisonFolders[0]
        case .googlePhotos: googlePhotosFolder
        case .library, .iCloud: nil
        }
    }
    var configuredOrigin: URL? {
        switch photoSource {
        case .folders: folderOrigin ?? folderSelection.reference?.lastLocation
        case .googlePhotos: folderOrigin ?? folderSelection.takeout?.lastLocation
        case .library, .iCloud: nil
        }
    }
    var comparisonSlots: Range<Int> { 1..<(folderSelection.targets.count + 1) }
    var hasMissingTargets: Bool { comparisonReconnectNeeded.dropFirst().contains(true) }
    var connectedTargets: [URL] { comparisonFolders.dropFirst().compactMap { $0 } }
    var selectedRoots: [URL] { folderOrigin.map { [$0] + connectedTargets } ?? [] }
    var canScanFolders: Bool {
        guard !working, folderOrigin != nil, !hasMissingTargets || (connectedTargetsOnly && !connectedTargets.isEmpty) else { return false }
        return PhotoFolderOrganizer.independentRoots(selectedRoots)
    }
    func lastKnownTarget(_ slot: Int) -> URL? {
        guard comparisonSlots.contains(slot) else { return nil }
        return folderSelection.targets[slot - 1].lastLocation
    }
    @Published private(set) var libraryScanReport: LibraryScanReport?
    @Published var libraryPreparation: LibraryAccessPreparation?
    @Published var libraryState = LibraryScanState()
    @Published var libraryRestartRequired = false
    @Published private(set) var libraryAuthorizationPending = false
    @Published private(set) var libraryComparisonFolder: URL?
    @Published private(set) var libraryComparisonReconnectNeeded = false
    @Published private(set) var libraryFolderReport: LibraryFolderComparisonReport?

    let organization: OrganizationSessionController
    private var organizationObservation: AnyCancellable?
    private let directoryBookmarks: DirectoryBookmarkStore
    private let directoryChooser: () -> URL?
    private let targetChooser: () -> [URL]
    private var folderSelection = ComparisonFolderSelection()
    private let photoLibrary: any PhotoLibraryAccessAdapter
    private let libraryMonitorFactory: (@escaping @Sendable () -> Void) -> LibraryAvailabilityMonitor?
    private let libraryFolderScan: @MainActor (URL, Bool, @escaping @Sendable (OrganizationScanUpdate)->Void) async throws -> LibraryFolderComparisonReport
    private let libraryFolderVisual: @MainActor (LibraryFolderComparisonReport, URL, @escaping @Sendable (OrganizationScanUpdate)->Void) async throws -> LibraryFolderComparisonReport
    private var libraryPreparationID = UUID()
    private var libraryAvailabilityMonitor: LibraryAvailabilityMonitor?
    private var libraryScanTask: Task<LibraryScanReport, Error>?
    private var libraryFolderTask: Task<LibraryFolderComparisonReport, Error>?
    private var cancelRequested = false

    var organizationPlan: PhotoOrganizationPlan? { get { organization.plan } set { organization.plan=newValue } }
    var organizationKeepers: [String:String] { get { organization.review.keepers } set { organization.review.keepers=newValue } }
    var organizationSelectedGroups: Set<String> { get { organization.review.selectedGroups } set { organization.review.selectedGroups=newValue } }
    var organizationSelectedCandidates: Set<String> { get { organization.review.selectedCandidates } set { organization.review.selectedCandidates=newValue } }
    var organizationCandidateKeepers: [String:String] { get { organization.review.candidateKeepers } set { organization.review.candidateKeepers=newValue } }
    var organizationScanProgress: OrganizationScanProgress? { get { organization.progress } set { organization.progress=newValue } }
    var organizationMessage: String { get { organization.message } set { organization.message=newValue } }
    var organizationActions: OrganizationActions? { organization.actions }
    var showOrganizationResults:Bool { libraryScanMode ? libraryScanReport != nil || libraryFolderReport != nil : organization.showingResults }
    func returnToOrganizationStart() {
        guard !working else { return }
        organization.returnToStart()
        libraryScanReport=nil; libraryFolderReport=nil
        organizationMessage=OrganizationInputLanguage.current[.inputHint]
    }
    init(directoryBookmarks: DirectoryBookmarkStore = .init(),
         engineFactory: (() throws -> EngineRunner)? = nil,
         supportDirectoryProvider: (() throws -> URL)? = nil,
         directoryChooser: (() -> URL?)? = nil,
         comparisonHelperURL: URL? = nil,
         photoLibrary: (any PhotoLibraryAccessAdapter)? = nil,
         libraryMonitorFactory: @escaping (@escaping @Sendable () -> Void) -> LibraryAvailabilityMonitor? = { LibraryAvailabilityMonitor(changed: $0) },
         libraryFolderScan: @escaping @MainActor (URL, Bool, @escaping @Sendable (OrganizationScanUpdate)->Void) async throws -> LibraryFolderComparisonReport = { try await LibraryFolderScanner.scan(folder:$0,allowNetwork:$1,progress:$2) },
         libraryFolderVisual: @escaping @MainActor (LibraryFolderComparisonReport, URL, @escaping @Sendable (OrganizationScanUpdate)->Void) async throws -> LibraryFolderComparisonReport = { try await LibraryFolderScanner.visual(report:$0,helper:$1,progress:$2) }) {
        self.directoryBookmarks=directoryBookmarks
        self.directoryChooser=directoryChooser ?? {
            let panel=NSOpenPanel()
            panel.canChooseFiles=false; panel.canChooseDirectories=true
            panel.canCreateDirectories=false; panel.allowsMultipleSelection=false
            return panel.runModal() == .OK ? panel.url : nil
        }
        if let directoryChooser {
            self.targetChooser = { directoryChooser().map { [$0] } ?? [] }
        } else {
            self.targetChooser = {
                let panel = NSOpenPanel()
                panel.canChooseFiles = false
                panel.canChooseDirectories = true
                panel.canCreateDirectories = false
                panel.allowsMultipleSelection = true
                return panel.runModal() == .OK ? panel.urls : []
            }
        }
        self.photoLibrary=photoLibrary ?? PhotoKitLibraryAccessAdapter()
        self.libraryMonitorFactory=libraryMonitorFactory
        self.libraryFolderScan=libraryFolderScan; self.libraryFolderVisual=libraryFolderVisual
        organization=OrganizationSessionController(engineFactory:engineFactory ?? { try EngineRunner() },
            support:supportDirectoryProvider ?? { try LocalPaths.supportDirectory() },helper:comparisonHelperURL)
        organizationObservation=organization.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        refreshComparisonFolders()
    }

    private func invalidateSelection() {
        organization.returnToStart()
        connectedTargetsOnly = false
        organizationMessage = OrganizationInputLanguage.current[.inputHint]
        refreshOrganizationSaved()
    }

    private func protect(_ url: URL) -> Bool {
        do {
            try organization.protectOrigin(url)
            return true
        } catch {
            organizationMessage = error.localizedDescription
            return false
        }
    }

    func chooseArchiveFolder() {
        guard !working, !libraryScanMode, let chosen = directoryChooser() else { return }
        do {
            try Self.checkFolderSet(selectedRoots + [chosen])
            try organization.setArchive(chosen)
        } catch { organizationMessage = error.localizedDescription }
    }

    func unprotectPreviousOrigin(_ url: URL) {
        guard !working, !libraryScanMode, configuredOrigin?.standardizedFileURL.resolvingSymlinksInPath().path != url.standardizedFileURL.path else { return }
        do {
            try organization.unprotect(url, current: configuredOrigin)
            invalidateSelection()
        } catch { organizationMessage = error.localizedDescription }
    }

    func chooseRecoveryFolder() -> URL? {
        guard !working else { return nil }
        return directoryChooser()
    }

    private static func checkFolderSet(_ urls: [URL]) throws {
        let resolved = urls.map { $0.standardizedFileURL.resolvingSymlinksInPath() }
        guard !resolved.contains(where: { $0.pathComponents.contains { $0.lowercased().hasSuffix(".photoslibrary") } }) else {
            throw OrganizationError.message(AppL10n.message("p5d3bc3732851"))
        }
        try PhotoFolderOrganizer.validateRoots(resolved)
    }

    private func saveSelection(_ updated: ComparisonFolderSelection) throws {
        try directoryBookmarks.saveComparisonSelection(updated)
        folderSelection = updated
    }

    func addComparisonFolders() {
        guard !working, !libraryScanMode else { return }
        appendComparisonFolders(targetChooser())
    }

    func appendComparisonFolders(_ choices: [URL]) {
        guard !working, !libraryScanMode, !choices.isEmpty else { return }
        do {
            try Self.checkFolderSet(selectedRoots + choices)
            let previous = Array(comparisonFolders.prefix(1 + folderSelection.targets.count))
            var updated = folderSelection
            updated.targets += try choices.map { try ComparisonFolderSelection.Folder($0) }
            updated.libraryTarget = updated.targets.first
            try saveSelection(updated)
            publishTargets(previous + choices.map { Optional($0) })
        } catch { organizationMessage = error.localizedDescription }
    }

    private func publishTargets(_ folders: [URL?]) {
        comparisonFolders = folders.count == 1 ? [folders[0], nil] : folders
        comparisonReconnectNeeded = [comparisonReconnectNeeded[0]] +
            (folders.count == 1 ? [false] : folders.dropFirst().map { $0 == nil })
        libraryComparisonFolder = comparisonFolders[1]
        libraryComparisonReconnectNeeded = comparisonReconnectNeeded[1]
        libraryFolderReport = nil
        invalidateSelection()
    }

    func removeComparisonFolder(_ slot: Int) {
        guard !working, !libraryScanMode, comparisonSlots.contains(slot) else { return }
        var updated = folderSelection
        updated.targets.remove(at: slot - 1)
        updated.libraryTarget = updated.targets.first
        do {
            try saveSelection(updated)
            var folders = comparisonFolders
            folders.remove(at: slot)
            publishTargets(folders)
        } catch { organizationMessage = error.localizedDescription }
    }

    func useConnectedTargetsOnly(_ enabled: Bool) {
        guard !working, !libraryScanMode, !enabled || (hasMissingTargets && !connectedTargets.isEmpty) else { return }
        organization.returnToStart()
        connectedTargetsOnly = enabled
        refreshOrganizationSaved()
    }

    func chooseComparisonFolder(_ slot: Int) {
        guard !working, comparisonFolders.indices.contains(slot), let chosen=directoryChooser() else { return }
        if photoSource == .googlePhotos && slot == 0 {
            selectGooglePhotosFolder(chosen)
            return
        }
        if chosen.pathComponents.contains(where:{ $0.lowercased().hasSuffix(".photoslibrary") }) {
            if slot == 0 {
                changeOrganizationSourceType(true)
                guard libraryScanMode else { return }
                organizationMessage=AppL10n.text("pacbd6463708b", source: "선택한 보관함을 직접 검사하지 않습니다. 기준 사진으로 사진 앱의 시스템 사진 보관함을 검사합니다. 연결 안내를 확인하세요.")
            } else {
                organizationMessage=AppL10n.text("p5d3bc3732851", source: "비교할 사진에는 일반 사진 폴더를 선택하세요. 사진 앱 보관함을 비교하려면 기준 사진의 종류를 ‘사진 앱 보관함’으로 바꾸세요.")
            }
            return
        }
        if slot == 1 && folderSelection.targets.isEmpty {
            appendComparisonFolders([chosen])
            return
        }
        do {
            var folders = comparisonFolders
            folders[slot] = chosen
            let reference = slot == 0 ? chosen : folderOrigin
            try Self.checkFolderSet([reference].compactMap { $0 } + folders.dropFirst().compactMap { $0 })
            let record = try ComparisonFolderSelection.Folder(chosen)
            var updated = folderSelection
            if slot == 0 {
                guard protect(chosen) else { return }
                updated.reference = record
            } else {
                updated.targets[slot - 1] = record
                updated.libraryTarget = updated.targets.first
            }
            try saveSelection(updated)
            if slot == 0 {
                comparisonFolders[0] = chosen
                comparisonReconnectNeeded[0] = false
                invalidateSelection()
            } else {
                publishTargets(folders)
            }
        } catch { organizationMessage = error.localizedDescription }
    }

    private func selectGooglePhotosFolder(_ folder: URL) {
        guard folder.isFileURL, !folder.pathComponents.contains(where: { $0.lowercased().hasSuffix(".photoslibrary") }),
              (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
            organizationMessage = AppL10n.message("cloud.invalidFolder")
            return
        }
        do {
            var updated = folderSelection
            updated.takeout = try ComparisonFolderSelection.Folder(folder)
            guard protect(folder) else { return }
            try saveSelection(updated)
            googlePhotosFolder = folder
            invalidateSelection()
        } catch { organizationMessage = error.localizedDescription }
    }

    func compareLibraryWithGooglePhotos() {
        guard libraryScanMode, !working, let folder = googlePhotosFolder else { return }
        setLibraryComparisonFolder(folder)
    }

    var canSwapFolders: Bool {
        !working && photoSource == .folders && !showOrganizationResults &&
        comparisonFolders.count == 2 && !comparisonReconnectNeeded.contains(true) && comparisonFolders.allSatisfy { $0 != nil }
    }

    func swapComparisonFolders() {
        guard canSwapFolders, let origin = comparisonFolders[0], let target = comparisonFolders[1] else { return }
        do {
            var updated = folderSelection
            updated.reference = try .init(target)
            updated.targets = [try .init(origin)]
            updated.libraryTarget = updated.targets.first
            guard protect(target) else { return }
            try saveSelection(updated)
            publishTargets([target, origin])
        } catch { organizationMessage = error.localizedDescription }
    }

    func refreshComparisonFolders() {
        guard !working else { return }
        do {
            var loaded = try directoryBookmarks.comparisonSelection()
            let reference = loaded.reference?.resolve()
            let targets = loaded.targets.indices.map { loaded.targets[$0].resolve() }
            googlePhotosFolder = loaded.takeout?.resolve()
            libraryComparisonFolder = loaded.libraryTarget?.resolve()
            libraryComparisonReconnectNeeded = loaded.libraryTarget != nil && libraryComparisonFolder == nil
            if loaded.reference != nil || loaded.takeout != nil || loaded.libraryTarget != nil || !loaded.targets.isEmpty {
                try directoryBookmarks.saveComparisonSelection(loaded)
            }
            folderSelection = loaded
            comparisonFolders = [reference] + (targets.isEmpty ? [nil] : targets)
            comparisonReconnectNeeded = [loaded.reference != nil && reference == nil] +
                (targets.isEmpty ? [false] : targets.map { $0 == nil })
            comparisonMessage = comparisonReconnectNeeded.contains(true) ? AppL10n.message("p30ea9eaa15eb") : ""
            invalidateSelection()
            if let origin = folderOrigin { _ = protect(origin) }
        } catch { organizationMessage = error.localizedDescription }
    }

    func cancel() {
        cancelRequested=true
        organization.pause()
        libraryScanTask?.cancel(); libraryFolderTask?.cancel()
        if libraryState.phase == .preparing {
            libraryPreparationID=UUID(); libraryState.phase = .stopped; working=false
        } else if libraryState.context != nil { libraryState.stop() }
    }

    func useOrganizationFolders() {
        changePhotoSource(.folders)
    }

    func preparePhotoLibrary() async {
        guard !working, !libraryRestartRequired, !libraryAuthorizationPending else { return }
        working=true; cancelRequested=false
        libraryState.phase = .preparing; libraryPreparation=nil; libraryScanReport=nil; libraryFolderReport=nil
        libraryAvailabilityMonitor=nil
        let preparationID=UUID(); libraryPreparationID=preparationID
        organizationMessage=AppL10n.text("pf48f8954f2b5", source: "사진 접근 권한과 접근 가능한 항목 수를 확인하고 있습니다.")
        defer { if libraryPreparationID == preparationID { working=false; status=organizationMessage } }
        do {
            var access=photoLibrary.authorization()
            if access == .none {
                libraryAuthorizationPending=true
                organizationMessage=AppL10n.text("pe9d071384d85", source: "macOS 사진 접근 권한의 응답을 기다리고 있습니다.")
                access=await photoLibrary.requestAuthorization()
                libraryAuthorizationPending=false
            }
            guard libraryPreparationID == preparationID else {
                if libraryScanMode && libraryState.phase == .stopped {
                    organizationMessage=AppL10n.text("pf974d62081f7", source: "검사 준비를 중단했습니다. 검사를 시작하지 않았습니다."); status=organizationMessage
                }
                return
            }
            guard !cancelRequested else { throw CancellationError() }
            let count=access == .full || access == .limited ? try photoLibrary.assetLocalIdentifiers().count : 0
            let preparation=LibraryAccessPreparation(access:access,count:count)
            libraryPreparation=preparation; libraryState.phase=libraryReadyForScan ? .ready : .idle
            organizationMessage=preparation.summary
            if access == .full || access == .limited {
                libraryAvailabilityMonitor=libraryMonitorFactory { [weak self] in
                    Task { @MainActor [weak self] in
                        guard let self,self.libraryPreparationID == preparationID else { return }
                        self.invalidateLibraryAccess()
                    }
                }
            }
        } catch {
            libraryState.phase=cancelRequested ? .stopped : .failed
            organizationMessage=cancelRequested ? AppL10n.text("p82113ac1830b", source: "검사 준비를 중단했습니다.") : AppL10n.text("p2035e697eb3f", source: "검사 준비 실패: \(error.localizedDescription)")
        }
    }

    func invalidateLibraryAccess() {
        guard libraryPreparation != nil || libraryState.context != nil else { return }
        libraryPreparation=nil; libraryScanReport=nil; libraryFolderReport=nil; libraryState.invalidate()
        libraryScanTask?.cancel(); libraryFolderTask?.cancel()
        organizationMessage=AppL10n.text("p8bf14c1a427b", source: "보관함이나 접근 상태가 변경되었습니다. 검사 준비를 다시 진행하세요. 보관함 연결을 변경했다면 PhotoMaster를 다시 열어 주세요.")
    }

    func openPhotosForLibraryConnection() {
        guard !working else { return }
        libraryAvailabilityMonitor=nil; libraryPreparationID=UUID()
        libraryPreparation=nil; libraryScanReport=nil; libraryFolderReport=nil; libraryState = .init()
        libraryRestartRequired=true
        organizationMessage=AppL10n.text("p51b4b5a45233", source: "사진 앱에서 보관함을 열고 시스템 사진 보관함으로 지정한 뒤 PhotoMaster를 다시 열어 주세요. iCloud 활성화는 필요하지 않습니다.")
        if let url=NSWorkspace.shared.urlForApplication(withBundleIdentifier:"com.apple.Photos") {
            NSWorkspace.shared.openApplication(at:url,configuration:.init())
        }
    }

    func scanPhotoLibrary(includeVisual: Bool = false, retry: Bool = false) async {
        guard !working,!libraryRestartRequired else { return }
        if libraryComparisonReconnectNeeded { organizationMessage=AppL10n.text("pec69dd2cb55b", source: "비교 폴더를 다시 연결하거나 선택해 주세요."); return }
        if libraryComparisonFolder != nil { await scanLibraryFolder(); return }
        guard let preparation=libraryPreparation,preparation.canScan,photoLibrary.authorization() == preparation.access else {
            libraryPreparation=nil; libraryScanReport=nil; libraryFolderReport=nil; libraryState.phase = .idle
            organizationMessage=AppL10n.text("p73aa8073abf3", source: "검사 준비에서 사진 접근 범위를 먼저 확인해 주세요."); return
        }
        let previous=retry ? libraryScanReport?.items ?? [] : []
        if !libraryScanMode { photoSource = .library }
        libraryScanReport=nil; organizationPlan=nil; working=true; cancelRequested=false; comparisonProgress=nil
        let runID=libraryState.begin(access:preparation.access),started=ProcessInfo.processInfo.systemUptime
        organizationScanProgress = .init(update:.init(phase:"library-access",title:AppL10n.text("p52669f6d932f", source: "사진 보관함 접근 확인"),current:0,total:0),started:started,phaseStarted:started)
        organizationMessage=AppL10n.text("p98de7626f68a", source: "시스템 사진 보관함을 읽고 있습니다.")
        defer { working=false; libraryScanTask=nil; organizationScanProgress=nil; status=organizationMessage }
        do {
            let network=allowICloudDownload
            let task=Task { [weak self] in try await PhotosLibraryScanner.scan(allowNetwork:network,includeVisual:includeVisual,previous:previous) { [weak self] update in
                Task { @MainActor [weak self] in
                    guard let self,self.working,self.libraryState.accepts(runID) else { return }
                    self.organizationScanProgress?.receive(update,at:ProcessInfo.processInfo.systemUptime)
                }
            } }
            libraryScanTask=task
            let report=try await task.value
            guard !cancelRequested,libraryState.accepts(runID) else { throw CancellationError() }
            libraryScanReport=report; libraryState.finish(runID,succeeded:true); organizationMessage=report.completionSummary
        } catch {
            libraryScanReport=nil
            if libraryState.context?.id == runID {
                libraryState.finish(runID,succeeded:false)
                organizationMessage=cancelRequested || error is CancellationError ? AppL10n.text("p858b461353a2", source: "검사가 중단되었습니다. 다시 검사는 처음부터 시작합니다.") : AppL10n.text("p445d7dc2da11", source: "보관함 검사 실패: \(error.localizedDescription)")
            }
        }
    }

    var libraryReadyForScan: Bool {
        guard let preparation=libraryPreparation else { return false }
        return libraryComparisonFolder != nil ? preparation.canCompareFolder : preparation.canScan
    }
    func chooseLibraryComparisonFolder() {
        guard !working,let chosen=directoryChooser() else { return }
        guard !chosen.pathComponents.contains(where:{ $0.lowercased().hasSuffix(".photoslibrary") }) else {
            organizationMessage=AppL10n.text("pc685bb63b04b", source: "비교할 일반 사진 폴더를 선택하세요. 보관함 파일 자체는 비교 폴더로 사용할 수 없습니다."); return
        }
        setLibraryComparisonFolder(chosen)
    }
    private func setLibraryComparisonFolder(_ chosen:URL) {
        updateLibraryTarget(chosen)
    }

    private func updateLibraryTarget(_ chosen: URL?) {
        do {
            var updated = folderSelection
            updated.libraryTarget = try chosen.map { try .init($0) }
            // PhotoKit supports one comparison folder. Its choice must never
            // replace an entry in an ordinary multi-volume selection.
            let shared = updated.targets.count <= 1
            if shared { updated.targets = updated.libraryTarget.map { [$0] } ?? [] }
            try saveSelection(updated)
            libraryComparisonFolder = chosen
            libraryComparisonReconnectNeeded = false
            libraryFolderReport = nil
            libraryScanReport = nil
            if shared {
                comparisonFolders[1] = chosen
                comparisonReconnectNeeded[1] = false
            }
            libraryState.phase = libraryReadyForScan ? .ready : .idle
            organizationMessage = chosen == nil ? AppL10n.message("p418c543c9420") : OrganizationInputLanguage.current[.inputHint]
        } catch { organizationMessage = error.localizedDescription }
    }
    func clearLibraryComparisonFolder() {
        guard !working else { return }
        updateLibraryTarget(nil)
    }
    private func scanLibraryFolder() async {
        guard let folder=libraryComparisonFolder,let preparation=libraryPreparation,preparation.canCompareFolder,photoLibrary.authorization() == preparation.access else {
            libraryPreparation=nil; libraryFolderReport=nil; libraryScanReport=nil; libraryState.phase = .idle
            organizationMessage=AppL10n.text("p73aa8073abf3", source: "검사 준비에서 사진 접근 범위를 먼저 확인해 주세요."); return
        }
        working=true; cancelRequested=false; libraryFolderReport=nil; libraryScanReport=nil
        let runID=libraryState.begin(access:preparation.access),started=ProcessInfo.processInfo.systemUptime
        organizationScanProgress = .init(update:.init(phase:"cross-start",title:AppL10n.text("p62284547457b", source: "보관함·폴더 비교 준비"),current:0,total:0),started:started,phaseStarted:started)
        defer { working=false; libraryFolderTask=nil; organizationScanProgress=nil; status=organizationMessage }
        do {
            let scan=libraryFolderScan,network=allowICloudDownload
            let task=Task { [weak self] in try await scan(folder,network) { [weak self] update in
                Task { @MainActor [weak self] in
                    guard let self,self.working,self.libraryState.accepts(runID) else { return }
                    self.organizationScanProgress?.receive(update,at:ProcessInfo.processInfo.systemUptime)
                }
            } }
            libraryFolderTask=task
            let report=try await task.value
            guard !cancelRequested,libraryState.accepts(runID) else { throw CancellationError() }
            libraryFolderReport=report; libraryState.finish(runID,succeeded:true); organizationMessage=report.summary
        } catch {
            if libraryState.context?.id == runID {
                libraryState.finish(runID,succeeded:false)
                organizationMessage=cancelRequested || error is CancellationError ? AppL10n.text("p0e3c9b0f7a0d", source: "보관함·폴더 비교를 중단했습니다. 결과를 확정하지 않았습니다.") : AppL10n.text("p1599073f392a", source: "보관함·폴더 비교 실패: \(error.localizedDescription)")
            }
        }
    }
    func analyzeLibraryFolderVisual() async {
        guard !working,let report=libraryFolderReport,!libraryRestartRequired else { return }
        guard photoLibrary.authorization() == report.library.access else { invalidateLibraryAccess(); return }
        working=true; cancelRequested=false
        let runID=libraryState.begin(access:report.library.access),started=ProcessInfo.processInfo.systemUptime
        organizationScanProgress = .init(update:.init(phase:"cross-visual",title:AppL10n.text("pf7df074d7279", source: "보관함·폴더 유사 분석"),current:0,total:0),started:started,phaseStarted:started)
        defer { working=false; libraryFolderTask=nil; organizationScanProgress=nil; status=organizationMessage }
        do {
            let helper=Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/PhotoMasterPreviewHelper.app/Contents/MacOS/PhotoMasterPreviewHelper"),analyze=libraryFolderVisual
            let task=Task { [weak self] in try await analyze(report,helper) { [weak self] update in
                Task { @MainActor [weak self] in
                    guard let self,self.working,self.libraryState.accepts(runID) else { return }
                    self.organizationScanProgress?.receive(update,at:ProcessInfo.processInfo.systemUptime)
                }
            } }
            libraryFolderTask=task
            let updated=try await task.value
            guard !cancelRequested,libraryState.accepts(runID) else { throw CancellationError() }
            libraryFolderReport=updated; libraryState.finish(runID,succeeded:true); organizationMessage=updated.summary
        } catch {
            if libraryState.context?.id == runID {
                libraryState.finish(runID,succeeded:false)
                if error is CancellationError || cancelRequested {
                    organizationMessage=AppL10n.text("pc1f48fb1d576", source: "추가 유사 분석을 중단했습니다. 이전 검사 시점의 결과만 유지합니다. 이후 변경 내용은 반영되지 않았습니다.")
                } else {
                    libraryFolderReport=nil
                    organizationMessage=AppL10n.text("pe6c6df4d03a2", source: "보관함·폴더 상태를 확인하지 못해 이전 결과를 무효화했습니다. 다시 검사하세요. \(error.localizedDescription)")
                }
            }
        }
    }
    func clearOrganizationTarget() {
        removeComparisonFolder(1)
    }
    func scanOrganization(includeVisual:Bool=false,resume:Bool=false) async {
        guard canScanFolders, let origin = folderOrigin else { return }
        let roots = selectedRoots
        var saved = folderSelection
        let reference = photoSource == .googlePhotos ? saved.takeout?.resolve() : saved.reference?.resolve()
        let current = saved.targets.indices.map { saved.targets[$0].resolve()?.path }
        guard reference?.path == origin.standardizedFileURL.resolvingSymlinksInPath().path,
              current == comparisonSlots.map({ comparisonFolders[$0]?.standardizedFileURL.resolvingSymlinksInPath().path }) else {
            refreshComparisonFolders()
            organizationMessage = AppL10n.message("pd24bccbe6af4")
            return
        }
        if roots.contains(where:{ $0.pathComponents.contains { $0.lowercased().hasSuffix(".photoslibrary") } }) {
            selectOrganizationLibrary(true)
            organizationMessage=AppL10n.text("pf76c0ed16a50", source: "사진 보관함 내부는 일반 폴더로 검사하지 않습니다. 아래 연결 안내를 확인하세요."); return
        }
        libraryScanReport=nil; libraryFolderReport=nil; working=true; cancelRequested=false
        defer { working=false; status=organizationMessage }
        let hasTakeout = googlePhotosFolder.map { export in
            roots.contains { $0.standardizedFileURL == export.standardizedFileURL }
        } ?? false
        await organization.scan(roots: roots, resume: resume, protectTakeoutMetadata: hasTakeout)
        if includeVisual,!cancelRequested { await organization.analyzeVisual() }
    }
    func analyzeLibraryVisual() async {
        guard !working,!libraryRestartRequired,let report=libraryScanReport else { return }
        guard photoLibrary.authorization() == report.access else { invalidateLibraryAccess(); return }
        working=true; cancelRequested=false
        let runID=libraryState.begin(access:report.access),started=ProcessInfo.processInfo.systemUptime
        organizationScanProgress = .init(update:.init(phase:"library-visual",title:AppL10n.text("pf83130566b13", source: "보관함 유사 분석"),current:0,total:report.items.count),started:started,phaseStarted:started)
        defer { working=false; libraryScanTask=nil; organizationScanProgress=nil; status=organizationMessage }
        do {
            let task=Task { [weak self] in try await PhotosLibraryScanner.analyze(report:report) { [weak self] update in
                Task { @MainActor [weak self] in
                    guard let self,self.working,self.libraryState.accepts(runID) else { return }
                    self.organizationScanProgress?.receive(update,at:ProcessInfo.processInfo.systemUptime)
                }
            } }
            libraryScanTask=task
            let result=try await task.value
            guard !cancelRequested,libraryState.accepts(runID) else { throw CancellationError() }
            libraryState.finish(runID,succeeded:true); libraryScanReport=result; organizationMessage=result.completionSummary
        } catch {
            if libraryState.context?.id == runID {
                libraryState.finish(runID,succeeded:false)
                organizationMessage=cancelRequested ? AppL10n.text("pcd0b78a88f5f", source: "추가 분석을 중단했습니다. 이전에 완료한 원본 검사 결과만 유지됩니다.") : AppL10n.text("p611e67c1f388", source: "추가 분석을 완료하지 못했습니다: \(error.localizedDescription). 이전 원본 검사 결과만 유지됩니다.")
            }
        }
    }
    func analyzeOrganizationVisual() async {
        guard !working,organizationPlan != nil else { return }
        working=true; cancelRequested=false
        defer { working=false; status=organizationMessage }
        await organization.analyzeVisual()
    }
    func applyOrganization(_ disposition:DuplicateDisposition,trashEmptyFolders:Bool=false) async {
        guard !working else { return }
        working=true; cancelRequested=false
        defer { working=false; status=organizationMessage }
        await organization.perform(disposition,trashEmptyFolders:trashEmptyFolders)
    }
    func restoreOrganizationCopies(recoveryFolder: URL? = nil) async {
        guard !working else { return }
        working=true
        defer { working=false; status=organizationMessage }
        await organization.restore(recoveryFolder: recoveryFolder)
    }
    func recoverOrganizationFolders() async {
        guard !working else { return }
        working=true
        defer { working=false; status=organizationMessage }
        await organization.recoverFolders()
    }
    func refreshOrganizationSaved() {
        guard let o = configuredOrigin else { organization.refreshSaved(roots: []); return }
        let targets = comparisonSlots.compactMap { slot in
            comparisonFolders[slot] ?? (connectedTargetsOnly ? nil : lastKnownTarget(slot))
        }
        guard connectedTargetsOnly || targets.count == comparisonSlots.count else {
            organization.refreshSaved(roots: [])
            return
        }
        organization.refreshSaved(roots: ([o] + targets).map { $0.standardizedFileURL.resolvingSymlinksInPath() })
    }
    func selectOrganizationLibrary(_ library: Bool) {
        changeOrganizationSourceType(library)
    }

    private func selectSource(_ source: PhotoSource) {
        guard !working else { return }
        let library = source.usesPhotoKit
        organization.returnToStart()
        photoSource = source; libraryScanReport=nil; libraryFolderReport=nil; organizationPlan=nil
        libraryPreparation=nil; libraryState = .init(); libraryAvailabilityMonitor=nil; libraryPreparationID=UUID()
        organizationMessage=library ? AppL10n.text("p4e351e01e564", source: "시스템 사진 보관함을 읽기 전용으로 검사합니다.") : OrganizationInputLanguage.current[.inputHint]
        if !library { refreshOrganizationSaved() }
    }
    func changeOrganizationSourceType(_ library: Bool) {
        changePhotoSource(library ? .library : .folders)
    }

    func changePhotoSource(_ source: PhotoSource) {
        guard !working, photoSource != source else { return }
        let library = source.usesPhotoKit
        // Both entries read the same system library. Never change download consent on navigation.
        if library && libraryScanMode {
            photoSource = source
            return
        }
        let disconnected=libraryScanMode ? libraryComparisonReconnectNeeded : comparisonReconnectNeeded[1]
        guard !disconnected else {
            organizationMessage=AppL10n.text("p04e6c23faa9f", source: "저장된 비교 사진 폴더를 찾을 수 없습니다. 다시 선택하거나 해제한 뒤 기준 사진의 종류를 바꾸세요."); return
        }
        if !library, let origin = source == .googlePhotos ? googlePhotosFolder : comparisonFolders[0] {
            guard protect(origin) else { return }
        }
        selectSource(source)
        if library && folderSelection.targets.count <= 1 &&
            (libraryComparisonReconnectNeeded || libraryComparisonFolder?.path != comparisonFolders[1]?.path) {
            updateLibraryTarget(comparisonFolders[1])
        }
    }
}
