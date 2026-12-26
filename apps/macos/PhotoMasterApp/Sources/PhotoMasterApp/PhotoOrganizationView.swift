import PhotoMasterLocalization
import SwiftUI
import AppKit

struct PhotoOrganizationView: View {
    @ObservedObject var model: PhotoMasterModel
    @State private var category: PhotoReviewCategory = .duplicates
    @State private var pending: DuplicateDisposition?
    @State private var disposition: DuplicateDisposition = .folder
    @State private var restoreConfirmation=false
    @State private var recoveryFolder: URL?
    @State private var releasingProtection: URL?
    @State private var showingProtection = false
    @State private var trashEmptyFolders=false
    @State private var showGalaxy = false
    @State private var sourcesExpanded=false
    @State private var libraryHelpExpanded = false
    @State private var focusCandidate: String?
    @State private var appearance: ColorScheme?
    private var libraryNotice: OrganizationLibraryNotice? {
        guard let plan = model.organizationPlan else { return nil }
        return .make(filesCount: plan.files.count, skippedLibraries: plan.skippedLibraries, issueCount: plan.issues.count)
    }
    private var hasResults: Bool { model.showOrganizationResults }

    private var selectedTarget: URL? { model.libraryScanMode ? model.libraryComparisonFolder : model.comparisonFolders[1] }
    private var targetDisconnected: Bool { model.libraryScanMode ? model.libraryComparisonReconnectNeeded : model.hasMissingTargets && !model.connectedTargetsOnly }
    private var input: OrganizationInputPresentation {
        .init(library:model.libraryScanMode, origin:model.folderOrigin?.lastPathComponent,
              target:model.libraryScanMode ? selectedTarget?.lastPathComponent : targetSummary, prepared:model.libraryReadyForScan)
    }
    private var targetSummary: String? {
        let names = model.connectedTargets.map(\.lastPathComponent)
        return names.isEmpty ? nil : names.joined(separator: ", ")
    }

    var body: some View {
        Group {
            if hasResults {
                results
            } else {
                start
            }
        }
        .background(WorkspaceColor.canvas)
        .foregroundStyle(WorkspaceColor.ink)
        .tint(WorkspaceColor.accent)
        .preferredColorScheme(appearance)
        .sheet(isPresented: $showGalaxy) {
            GalaxyComparisonView(origin: model.folderOrigin)
        }
        .onChange(of:hasResults) { _, ready in if ready { sourcesExpanded=false } }
        .onChange(of:model.organization.revision) { pending=nil }
        .sheet(isPresented:Binding(get:{ pending != nil },set:{ if !$0 { pending=nil } })) {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text(AppL10n.message("p6d3ae9061aea")).font(.title2.bold())
                    Spacer()
                    AppearanceButton(override: $appearance)
                }
                Text(AppL10n.message("duplicates.hint")).font(.callout).foregroundStyle(WorkspaceColor.muted)
                if let actions = model.organization.actionsSnapshot {
                    confirmationSummary(actions)
                }
                HStack {
                    Button(AppL10n.message("folders.archive")) { model.chooseArchiveFolder() }
                    if model.organization.archiveURL == nil {
                        Text(AppL10n.message("personal.chooseArchive")).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Picker(AppL10n.text("pdc274ca95a58", source: "사본 처리 방식"),selection:Binding(get:{pending ?? disposition},set:{pending=$0;disposition=$0})) {
                    Text(AppL10n.text("p591bc88ca27b", source: "중복 사진 폴더")).tag(DuplicateDisposition.folder)
                    Text(AppL10n.text("pe4c9ff36de6c", source: "휴지통")).tag(DuplicateDisposition.trash)
                }
                .pickerStyle(.segmented)
                if (pending ?? disposition) == .trash {
                    Label(AppL10n.text("p6372138a19bc", source: "휴지통으로 이동한 파일은 복원 메뉴에서 자동으로 되돌릴 수 없습니다. 마우스로 직접 '정리하기'를 클릭하세요."), systemImage: "exclamationmark.triangle.fill")
                        .font(.callout.weight(.medium)).foregroundStyle(WorkspaceColor.danger)
                        .fixedSize(horizontal: false, vertical: true).workspaceCard(padding: 12)
                }
                PhotoReviewCheckbox(AppL10n.text("review.emptyOption",source:"정리 후 빈 하위 폴더도 휴지통으로 보내기"),isOn:$trashEmptyFolders)
                if trashEmptyFolders {
                    Text(AppL10n.text("review.emptyHint",source:"이번 정리로 비는 하위 폴더만 보냅니다. 기준·비교 최상위 폴더는 유지합니다. 폴더 복원은 Finder에서 할 수 있습니다.")).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Spacer()
                    Button(AppL10n.text("pbe876433993a", source: "취소")) { pending=nil }.keyboardShortcut(.cancelAction).buttonStyle(PhotoReviewButtonStyle())
                    let applyButton = Button(AppL10n.text("p1621f556ca80", source: "정리하기")) {
                        let mode=pending ?? .folder; pending=nil
                        let emptyFolders=trashEmptyFolders
                        Task { await model.applyOrganization(mode,trashEmptyFolders:emptyFolders) }
                    }.disabled(model.working || model.organization.actionsPending || model.organization.actionError != nil || model.organization.actionsSnapshot == nil || model.organization.archiveURL == nil)
                    .buttonStyle(PhotoReviewButtonStyle(prominent:true, destructive:pending == .trash))

                    if (pending ?? disposition) == .trash {
                        applyButton
                    } else {
                        applyButton.keyboardShortcut(.defaultAction)
                    }
                }
            }
            .padding(24).frame(width: 490).fixedSize(horizontal: false, vertical: true)
            .background(WorkspaceColor.canvas).tint(WorkspaceColor.accent)
            .preferredColorScheme(appearance)
        }
        .alert(AppL10n.message("folders.unprotect"), isPresented: Binding(
            get: { releasingProtection != nil }, set: { if !$0 { releasingProtection = nil } }
        ), presenting: releasingProtection) { url in
            Button(AppL10n.message("folders.unprotect"), role: .destructive) { model.unprotectPreviousOrigin(url) }
            Button(AppL10n.message("pbe876433993a"), role: .cancel) {}
        } message: { url in
            Text(url.path + "\n" + AppL10n.message("folders.unprotectHint"))
        }
        .sheet(isPresented:$restoreConfirmation, onDismiss: { recoveryFolder = nil }) {
            VStack(alignment: .leading, spacing: 20) {
                HStack {
                    Label(AppL10n.message("duplicates.undo"), systemImage: "arrow.uturn.backward.circle.fill")
                        .font(.title2.bold()).foregroundStyle(WorkspaceColor.accent)
                    Spacer()
                    AppearanceButton(override: $appearance)
                }
                Text(AppL10n.text("duplicates.undoHint", source: "이동한 중복 사본을 원래 위치로 돌립니다. 같은 이름의 파일은 덮어쓰지 않습니다.")).fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: 8) {
                    Text(AppL10n.message("folders.recoveryHint")).font(.callout).fixedSize(horizontal: false, vertical: true)
                    if let recoveryFolder { folderPath(recoveryFolder, placeholder: "") }
                    HStack {
                        Button(AppL10n.message("folders.recoveryFolder")) {
                            if let url = model.chooseRecoveryFolder() { recoveryFolder = url }
                        }.accessibilityIdentifier("organize-recovery-location")
                        if recoveryFolder != nil {
                            Button(AppL10n.message("p293182ec397e")) { recoveryFolder = nil }
                        }
                    }.buttonStyle(PhotoReviewButtonStyle())
                }
                HStack {
                    Spacer()
                    Button(AppL10n.text("pbe876433993a", source: "취소")) { restoreConfirmation=false }.keyboardShortcut(.cancelAction).buttonStyle(PhotoReviewButtonStyle())
                    Button(AppL10n.text("duplicates.undo", source: "정리 되돌리기")) {
                        let selected = recoveryFolder
                        restoreConfirmation=false
                        Task { await model.restoreOrganizationCopies(recoveryFolder: selected) }
                    }
                        .keyboardShortcut(.defaultAction).buttonStyle(PhotoReviewButtonStyle(prominent:true))
                }
            }
            .padding(24).frame(width: 420).fixedSize(horizontal: false, vertical: true)
            .background(WorkspaceColor.canvas).tint(WorkspaceColor.accent)
            .preferredColorScheme(appearance)
        }
    }

    private var results: some View {
        VStack(alignment: .leading, spacing: 0) {
            header.padding(.horizontal, 16).padding(.vertical, 10)
            Divider()
            if sourcesExpanded {
                ScrollView { sources.padding(16) }.frame(maxHeight: 220)
                Divider()
            }
            if model.organizationScanProgress != nil || model.comparisonProgress != nil {
                scanProgress.padding(16)
            }
            if let report = model.libraryFolderReport, model.libraryScanMode, !model.working {
                LibraryFolderComparisonView(report:report,onVisual:{ Task { await model.analyzeLibraryFolderVisual() } })
                    .disabled(model.working).frame(minHeight:240).layoutPriority(1).id(report.id)
            } else if let report = model.libraryScanReport {
                LibraryScanResultsView(report: report, onRetry: { Task { await model.scanPhotoLibrary(retry:true) } }, onVisual: { Task { await model.analyzeLibraryVisual() } })
                    .disabled(model.working)
                    .frame(minHeight: 240).layoutPriority(1)
            } else if let plan = model.organizationPlan {
                if let notice = libraryNotice {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(notice.title).font(.headline)
                        ForEach(notice.libraries, id: \.self) { Text($0).font(.caption).textSelection(.enabled) }
                        Text(AppL10n.text("p5f124cabe98d", source: "일반 폴더 검사에서는 사진 보관함 내부를 읽지 않습니다.")).foregroundStyle(.secondary)
                        Button(AppL10n.text("pbd242a006346", source: "사진 앱 보관함 검사 안내")) { model.changeOrganizationSourceType(true) }
                            .buttonStyle(PhotoReviewButtonStyle()).disabled(model.working)
                    }.padding(20).accessibilityIdentifier("unscanned-libraries")
                }
                if libraryNotice?.blocksEmptyResults == true {
                    Spacer()
                } else if plan.files.isEmpty && plan.issues.isEmpty {
                    Text(AppL10n.text("p48c0e71dcd31", source: "검사할 일반 파일이 없습니다")).padding(20)
                    Spacer()
                } else {
                    OrganizationReviewResults(model: model, plan: plan, category: $category, focusCandidate: $focusCandidate, disposition: disposition)
                        .frame(minHeight: 240).layoutPriority(1)
                        .id(plan.rootIDs.map { "\($0.device):\($0.inode)" }.joined(separator: "|"))
                }
            } else if hasResults,!model.libraryScanMode, let receipt=model.organization.receipt, !model.working {
                OrganizationOperationResultsView(receipt:receipt).frame(minHeight:240).layoutPriority(1)
            } else {
                Spacer()
            }
            Divider()
            footer.padding(.horizontal, 20).padding(.vertical, 12)
        }
    }

    private var start: some View {
        HStack(spacing: 0) {
            sourceSidebar
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                header.padding(.horizontal, 20).padding(.vertical, 12)
                Divider()
                GeometryReader { geometry in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            sources
                            startStatus
                        }
                        .frame(maxWidth: 680)
                        .padding(22)
                        .frame(maxWidth: .infinity, minHeight: geometry.size.height)
                    }
                }
                Divider()
                HStack {
                    Image(systemName: model.libraryScanMode ? "eye" : "checkmark.shield")
                    Text(model.libraryScanMode ? AppL10n.message("p7d22265323df") : AppL10n.message("duplicates.hint"))
                }
                .font(.callout).foregroundStyle(WorkspaceColor.muted).padding(16)
            }
        }
    }

    @ViewBuilder private var startStatus: some View {
        if model.canScanFolders, model.organizationPlan == nil, let saved=model.organization.savedSession {
            HStack {
                Text(AppL10n.text("p58cbe982c3b8", source: "저장된 검사 · \(AppL10n.date(saved.created))")).font(.caption)
                Spacer()
                Button(AppL10n.text("paee225c6c1f7", source: "이어하기")) { Task { await model.scanOrganization(resume:true) } }.accessibilityIdentifier("organize-resume")
                Button(AppL10n.text("pdadece491f0b", source: "새로 검사")) { Task { await model.scanOrganization() } }
            }.buttonStyle(PhotoReviewButtonStyle()).workspaceCard()
        }
        if model.organizationScanProgress != nil || model.comparisonProgress != nil {
            scanProgress.workspaceCard()
        }
        if model.libraryScanMode {
            if model.working { Text(libraryPhaseTitle).font(.headline) }
            footer
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Text(model.working ? AppL10n.text("pfec12a689c01", source: "검사 중") : AppL10n.text("p24013022e6f4", source: "검사 대기")).font(.headline)
                Text(AppL10n.storedMessage(model.organizationMessage)).foregroundStyle(WorkspaceColor.muted).textSelection(.enabled)
                if !model.working && model.organization.folderAccessDenied {
                    Button(AppL10n.text("p1fb23ed152d9", source: "시스템 설정 열기")) {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders"),
                           NSWorkspace.shared.open(url) {
                        } else {
                            NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/System Settings.app", isDirectory: true))
                        }
                    }
                    .buttonStyle(PhotoReviewButtonStyle())
                    .accessibilityIdentifier("folder-privacy-settings")
                }
            }
            if model.organization.receipt != nil && !model.working { footer.workspaceCard() }
        }
    }

    private var sourceSidebar: some View {
        VStack(alignment: .leading, spacing: 22) {
            VStack(alignment: .leading, spacing: 5) {
                sidebarTitle(AppL10n.message("workspace.sources"))
                sourceChoice(.folders, input.language[.photoFolder], "folder")
                sourceChoice(.library, input.language[.photoLibrary], "photo.stack")
                sourceChoice(.iCloud, AppL10n.message("cloud.icloud"), "icloud")
                sourceChoice(.googlePhotos, AppL10n.message("cloud.google"), "square.and.arrow.down")
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("organization-origin-kind")
            if (!model.libraryScanMode && !model.selectedRoots.isEmpty) || selectedTarget != nil {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        sidebarTitle(AppL10n.message("workspace.folders"))
                        if model.libraryScanMode {
                            if let url = selectedTarget { folderShortcut(url, 1) }
                        } else {
                            ForEach(Array(model.selectedRoots.enumerated()), id: \.offset) { index, url in
                                folderShortcut(url, index)
                            }
                        }
                    }
                }
            }
            Spacer()
            Label(AppL10n.message(model.libraryScanMode ? "workspace.readOnly" : "workspace.local"),
                  systemImage: model.libraryScanMode ? "eye" : "internaldrive")
                .font(.caption.weight(.medium)).foregroundStyle(WorkspaceColor.muted).padding(8)
        }
        .padding(.horizontal, 14).padding(.vertical, 20)
        .frame(width: 214).background(WorkspaceColor.sidebar)
    }

    private func sidebarTitle(_ title: String) -> some View {
        Text(title).font(.caption.bold()).foregroundStyle(WorkspaceColor.muted)
            .padding(.leading, 9).padding(.bottom, 4)
    }

    private func sourceChoice(_ source: PhotoSource, _ title: String, _ symbol: String) -> some View {
        let selected = source == model.photoSource
        return Button { model.changePhotoSource(source) } label: {
            HStack {
                Image(systemName: symbol).frame(width: 18)
                Text(title).font(.callout.weight(.semibold))
                Spacer(minLength: 0)
                if selected { Image(systemName: "checkmark").font(.caption.bold()) }
            }
            .padding(10)
            .foregroundStyle(selected ? WorkspaceColor.onAccent : WorkspaceColor.ink)
            .background(selected ? WorkspaceColor.accent : .clear, in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(model.working)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("organization-source-\(source.rawValue)")
    }

    private func folderShortcut(_ url: URL, _ slot: Int) -> some View {
        Button { NSWorkspace.shared.activateFileViewerSelecting([url]) } label: {
            HStack {
                Image(systemName: "folder").foregroundStyle(WorkspaceColor.muted)
                Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                if !model.libraryScanMode, model.organization.scannedRoots.map(\.path) == model.selectedRoots.map(\.path),
                   let counts = model.organization.scannedFileCounts, counts.indices.contains(slot) {
                    Text(counts[slot].formatted()).font(.caption.monospacedDigit())
                }
            }.padding(8).contentShape(Rectangle())
        }.buttonStyle(.plain).help(url.path)
    }

    private var libraryPhaseTitle: String {
        switch model.libraryState.phase {
        case .idle: AppL10n.text("pab7afbf246e7", source: "검사 준비 전")
        case .preparing: AppL10n.text("pc6fe777292d4", source: "검사 준비 중")
        case .ready: AppL10n.text("p89346cee704c", source: "검사 준비 완료")
        case .scanning: AppL10n.text("pfec12a689c01", source: "검사 중")
        case .stopping: AppL10n.text("p0bc794996a39", source: "중지 중")
        case .stopped: AppL10n.text("p29f1e7e9b200", source: "검사 중단")
        case .completed: AppL10n.text("p45ebb1ae6cf1", source: "검사 완료")
        case .failed: AppL10n.text("p68cf9e56eff4", source: "검사 확인 필요")
        }
    }

    private var sourceSummary: String {
        switch model.photoSource {
        case .iCloud: AppL10n.message("cloud.icloud") + " · " + input.summary
        case .googlePhotos: AppL10n.message("cloud.google") + " · " + input.summary
        default: input.summary
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            if hasResults {
                Button(AppL10n.text("review.home", source: "처음 화면")) {
                    pending=nil; category = .duplicates; focusCandidate=nil; sourcesExpanded=false
                    model.returnToOrganizationStart()
                }.disabled(model.working).buttonStyle(PhotoReviewButtonStyle()).accessibilityIdentifier("organize-home")
                Button { sourcesExpanded.toggle() } label: {
                    Label(AppL10n.message("p15cdfe948f5f"), systemImage: sourcesExpanded ? "chevron.up" : "chevron.down")
                }.buttonStyle(.plain)
            } else {
                Text("PhotoMaster GT").font(.headline)
            }
            Text(sourceSummary).font(.callout).foregroundStyle(WorkspaceColor.muted)
                .lineLimit(1).truncationMode(.middle).accessibilityIdentifier("organization-operation-summary")
            Spacer(minLength: 0)
            AppearanceButton(override: $appearance)
            if !model.working && (!hasResults || sourcesExpanded) {
                scanButton
            }
            if model.working {
                Button(model.libraryScanMode ? (model.libraryState.phase == .stopping ? AppL10n.text("p0bc794996a39", source: "중지 중") : AppL10n.text("p9435a26216ce", source: "검사 중지")) : (model.organization.pausing ? AppL10n.text("p0bc794996a39", source: "중지 중") : AppL10n.text("p4f51c0c8ada8", source: "일시정지"))) { model.cancel() }
                    .disabled(model.libraryScanMode && model.libraryState.phase == .stopping)
                    .buttonStyle(PhotoReviewButtonStyle()).accessibilityIdentifier("organize-stop")
            }
        }
    }

    private var scanButton: some View {
        Button(input.primaryTitle) {
            Task {
                if model.libraryScanMode {
                    if model.libraryReadyForScan { await model.scanPhotoLibrary() }
                    else { await model.preparePhotoLibrary() }
                } else { await model.scanOrganization() }
            }
        }.disabled((!model.libraryScanMode && !model.canScanFolders) || targetDisconnected || model.working || (model.libraryScanMode && (model.libraryRestartRequired || model.libraryAuthorizationPending)))
            .buttonStyle(PhotoReviewButtonStyle(prominent:!hasResults)).accessibilityIdentifier("organize-scan")
    }

    private var sources: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 10) {
                step("01", input.language[.reference])
                if model.libraryScanMode {
                    if model.photoSource == .iCloud {
                        Label(AppL10n.message("cloud.icloud"), systemImage: "icloud").font(.headline)
                        sourceHint("cloud.icloudHint")
                    } else {
                        Label(AppL10n.message("p1a9453a40eb5"), systemImage: "photo.stack").font(.headline)
                        sourceHint("p8d5c09915219")
                    }
                    PhotoReviewCheckbox(AppL10n.message("pff1ca5b728d2"), isOn: $model.allowICloudDownload)
                        .disabled(model.working)
                        .accessibilityIdentifier("organization-icloud-download")
                    if model.libraryPreparation == nil {
                        Label(AppL10n.message("p0144a83b2329"), systemImage: "lock.shield").foregroundStyle(WorkspaceColor.accent)
                    }
                    if let preparation=model.libraryPreparation {
                        HStack {
                            Text(preparation.summary).font(.caption).accessibilityIdentifier("library-access-summary")
                            Button(AppL10n.text("p86cebcee7e8f", source: "다시 확인")) { Task { await model.preparePhotoLibrary() } }
                                .buttonStyle(PhotoReviewButtonStyle()).disabled(model.working || model.libraryRestartRequired || model.libraryAuthorizationPending)
                        }
                    }
                } else {
                    if model.photoSource == .googlePhotos {
                        HStack {
                            Label(AppL10n.message("cloud.google"), systemImage: "square.and.arrow.down").font(.headline)
                            Spacer()
                            if let url = URL(string: "https://takeout.google.com/") {
                                Link(destination: url) {
                                    Label("Google Takeout", systemImage: "arrow.up.right.square")
                                }.accessibilityIdentifier("organization-open-takeout")
                            }
                        }
                        sourceHint("cloud.takeoutHint")
                        folderSelection(0, placeholder: AppL10n.message("cloud.selectExport"))
                    } else {
                        folderSelection(0, placeholder: input.language[.selectReference])
                    }
                    if model.folderOrigin != nil {
                        Label(AppL10n.message("workspace.readOnly"), systemImage: "lock.fill")
                            .font(.caption.weight(.medium)).foregroundStyle(WorkspaceColor.accent)
                    }
                    if model.photoSource == .folders && model.comparisonReconnectNeeded[0] {
                        Text(model.comparisonMessage).font(.caption).foregroundStyle(WorkspaceColor.danger)
                    }
                }
            }.workspaceCard(selected: model.photoSource != .folders)
            if !model.libraryScanMode && !hasResults {
                Button { model.swapComparisonFolders() } label: {
                    Label(AppL10n.message("workspace.swap"), systemImage: "arrow.up.arrow.down")
                }
                .buttonStyle(PhotoReviewButtonStyle()).disabled(!model.canSwapFolders)
                .accessibilityIdentifier("organization-swap")
                .frame(maxWidth: .infinity)
            }
            VStack(alignment: .leading, spacing: 10) {
                step("02", input.language[.comparison] + " · " + AppL10n.message("workspace.optional"))
                if model.libraryScanMode {
                    HStack(spacing:10) {
                        folderPath(selectedTarget, placeholder: AppL10n.message(targetDisconnected ? "p60271345a8b2" : "p99d233db0aae"))
                        Button(AppL10n.message(selectedTarget == nil ? "pab437c2c5679" : "p16f64fe47b16")) {
                            model.chooseLibraryComparisonFolder()
                        }.accessibilityIdentifier("organization-target-select")
                        if selectedTarget != nil || targetDisconnected {
                            Button(AppL10n.message("p293182ec397e")) { model.clearLibraryComparisonFolder() }
                        }
                    }.disabled(model.working).buttonStyle(PhotoReviewButtonStyle())
                } else {
                    comparisonTargets
                }
                if !model.libraryScanMode && !hasResults {
                    Button { showGalaxy = true } label: {
                        Label(AppL10n.message("galaxy.title"), systemImage: "cable.connector")
                    }.buttonStyle(PhotoReviewButtonStyle()).disabled(model.working)
                        .accessibilityIdentifier("organization-galaxy")
                }
                if model.libraryScanMode, let export = model.googlePhotosFolder, selectedTarget != export {
                    Button { model.compareLibraryWithGooglePhotos() } label: {
                        Label(AppL10n.message("cloud.useExport") + " · " + export.lastPathComponent, systemImage: "folder")
                            .lineLimit(1).truncationMode(.middle)
                    }
                    .buttonStyle(PhotoReviewButtonStyle()).disabled(model.working)
                    .accessibilityIdentifier("organization-use-takeout")
                }
                if !model.libraryScanMode && !model.selectedRoots.isEmpty && !PhotoFolderOrganizer.independentRoots(model.selectedRoots) {
                    Label(AppL10n.message("targets.overlap"), systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(WorkspaceColor.danger)
                }
                if model.libraryScanMode || !model.hasMissingTargets {
                    Text(AppL10n.message(targetDisconnected ? "p43759f650ca3" : "p321ef0bcef07"))
                        .font(.caption).foregroundStyle(WorkspaceColor.muted).fixedSize(horizontal:false,vertical:true)
                }
            }.workspaceCard()
            if !model.libraryScanMode { archiveAndProtection }
            if model.libraryScanMode {
                DisclosureGroup(AppL10n.text("pc5a88dd489d6", source: "다른 보관함 연결 · iCloud 옵션"), isExpanded:$libraryHelpExpanded) {
                    VStack(alignment:.leading, spacing:8) {
                        Text(AppL10n.text("p722da0e70720", source: "1. 사진 앱에서 원하는 보관함을 엽니다.\n2. 사진 앱 설정에서 시스템 사진 보관함으로 지정합니다.\n3. PhotoMaster를 종료한 뒤 다시 엽니다."))
                        Text(AppL10n.text("pac250fab0d8f", source: "사진 앱에서 여는 것만으로는 검사 대상이 바뀌지 않습니다. iCloud를 켤 필요는 없습니다.")).foregroundStyle(.secondary)
                        Button(AppL10n.text("p52d02d14e8c7", source: "사진 앱 열기 · 연결 변경 준비")) { model.openPhotosForLibraryConnection() }.disabled(model.working)
                    }.font(.callout).frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 6)
                }.workspaceCard()
                if model.libraryRestartRequired { Text(AppL10n.text("p457523c99cb8", source: "연결 설정을 확인한 뒤 PhotoMaster를 다시 열어 주세요.")).font(.callout) }
            }
        }
    }

    private var comparisonTargets: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(model.comparisonSlots, id: \.self) { slot in
                let url = model.comparisonFolders[slot]
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        folderPath(url ?? model.lastKnownTarget(slot), placeholder: AppL10n.message("p60271345a8b2"))
                        if url == nil {
                            Label(AppL10n.message("folders.disconnected"), systemImage: "externaldrive.badge.xmark")
                                .font(.caption).foregroundStyle(WorkspaceColor.danger)
                        } else if let url, OrganizationArchive.overlaps(url,model.organization.protectedRoots) {
                            Label(AppL10n.message("workspace.readOnly"), systemImage: "lock.fill")
                                .font(.caption).foregroundStyle(WorkspaceColor.accent)
                        }
                    }
                    Button(AppL10n.message("p16f64fe47b16")) { model.chooseComparisonFolder(slot) }
                        .accessibilityIdentifier("organization-target-change-\(slot)")
                    Button(AppL10n.message("p293182ec397e")) { model.removeComparisonFolder(slot) }
                        .accessibilityIdentifier("organization-target-remove-\(slot)")
                }
            }
            HStack {
                Button { model.addComparisonFolders() } label: {
                    Label(AppL10n.message("folders.add"), systemImage: "plus")
                }.accessibilityIdentifier("organization-target-select")
                Button(AppL10n.message("p86cebcee7e8f")) { model.refreshComparisonFolders() }
                    .accessibilityIdentifier("organization-folder-reconnect")
            }
            if model.hasMissingTargets {
                Text(model.comparisonMessage).font(.caption).foregroundStyle(WorkspaceColor.muted)
                if !model.connectedTargets.isEmpty {
                    Toggle(AppL10n.message("folders.connectedOnly"), isOn: Binding(
                        get: { model.connectedTargetsOnly }, set: { model.useConnectedTargetsOnly($0) }
                    )).accessibilityIdentifier("organization-connected-only")
                }
            }
        }.disabled(model.working).buttonStyle(PhotoReviewButtonStyle())
    }

    private var archiveAndProtection: some View {
        VStack(alignment: .leading, spacing: 10) {
            step("03", AppL10n.message("folders.archive"))
            HStack(spacing: 10) {
                folderPath(model.organization.archiveURL, placeholder: AppL10n.message("p99d233db0aae"))
                Button(AppL10n.message(model.organization.archiveURL == nil ? "pab437c2c5679" : "p16f64fe47b16")) {
                    model.chooseArchiveFolder()
                }.buttonStyle(PhotoReviewButtonStyle()).accessibilityIdentifier("organization-archive-select")
            }
            Text(AppL10n.message("folders.archiveHint")).font(.caption).foregroundStyle(WorkspaceColor.muted)
                .fixedSize(horizontal: false, vertical: true)
            if !model.organization.protectedRoots.isEmpty {
                DisclosureGroup(AppL10n.message("folders.protected"), isExpanded: $showingProtection) {
                    ForEach(model.organization.protectedRoots, id: \.path) { url in
                        HStack(spacing: 10) {
                            folderPath(url, placeholder: "")
                            if url.path == model.configuredOrigin?.standardizedFileURL.resolvingSymlinksInPath().path {
                                Label(input.language[.reference], systemImage: "lock.fill").font(.caption)
                            } else {
                                Button(AppL10n.message("folders.unprotect")) { releasingProtection = url }
                                    .buttonStyle(PhotoReviewButtonStyle())
                            }
                        }.padding(.top, 8)
                    }
                }
            }
        }.disabled(model.working).workspaceCard()
    }

    private func sourceHint(_ key: String) -> some View {
        Text(AppL10n.message(key)).font(.callout).foregroundStyle(WorkspaceColor.muted)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func step(_ number: String, _ text: String) -> some View {
        Text(number + " · " + text).font(.callout.bold()).foregroundStyle(WorkspaceColor.accent)
    }

    private func folderSelection(_ slot:Int, placeholder:String) -> some View {
        HStack(spacing:10) {
            folderPath(model.configuredOrigin, placeholder:placeholder)
            Button(model.folderOrigin == nil ? AppL10n.text("pab437c2c5679", source: "폴더 선택") : AppL10n.text("p16f64fe47b16", source: "변경")) { model.chooseComparisonFolder(slot) }
                .disabled(model.working).keyboardShortcut("o", modifiers: .command)
                .buttonStyle(PhotoReviewButtonStyle()).accessibilityIdentifier("organization-folder-\(slot)")
        }
    }

    private func folderPath(_ url:URL?, placeholder:String) -> some View {
        VStack(alignment:.leading, spacing:2) {
            Text(url?.lastPathComponent ?? placeholder).font(.title3.bold()).lineLimit(1).truncationMode(.middle)
            if let url {
                Text(url.path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    .textSelection(.enabled).help(url.path)
            }
        }.frame(maxWidth:.infinity, alignment:.leading)
    }

    @ViewBuilder private var scanProgress: some View {
        if let progress = model.organizationScanProgress {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                VStack(alignment: .leading, spacing: 8) {
                    Text(progress.stageLabel).font(.headline)
                    Text(progress.counts).monospacedDigit()
                    if progress.update.totalBytes > 0 {
                        ProgressView(value: Double(progress.update.bytesRead), total: Double(progress.update.totalBytes))
                    } else if progress.update.total > 0 {
                        ProgressView(value: Double(progress.update.current), total: Double(progress.update.total))
                    } else {
                        ProgressView().controlSize(.small)
                    }
                    Text(progress.timing(at: ProcessInfo.processInfo.systemUptime)).monospacedDigit()
                    if let file = progress.update.file {
                        Text(file).font(.caption).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                    Text(AppL10n.text("p201d13f5b70f", source: "현재 단계의 예상 시간입니다. 다음 단계에서 다시 계산합니다."))
                        .font(.caption).foregroundStyle(.secondary)
                }.accessibilityIdentifier("organization-scan-progress")
            }
        } else if let progress = model.comparisonProgress {
            VStack(alignment: .leading, spacing: 8) {
                Text(progress.localizedPhase).font(.headline)
                if progress.total > 0 {
                    ProgressView(value: Double(progress.current), total: Double(progress.total))
                    Text(AppL10n.text("pfb873eb164c4", source: "\(progress.current) / \(progress.total)개")).monospacedDigit()
                }
            }
        }
    }

    @ViewBuilder private var footer: some View {
        if model.libraryScanMode {
            if model.organizationMessage != model.libraryPreparation?.summary {
                Text(AppL10n.storedMessage(model.organizationMessage)).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            }
        } else if model.organizationPlan != nil, libraryNotice?.blocksEmptyResults != true {
            VStack(alignment:.leading,spacing:8) {
                Text(AppL10n.storedMessage(model.organizationMessage)).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                if let actions=model.organization.actionsSnapshot {
                    HStack(spacing:12) {
                        HStack(spacing: 12) {
                            Text(AppL10n.text("duplicates.summary", source: "정리할 중복 사본 \(actions.duplicateCount.formatted())개"))
                            Text(AppL10n.text("pf5f5b817b63e", source: "처리 대상 용량 \(FolderAnalysis.formattedBytes(UInt64(clamping:actions.duplicateBytes)))")).font(.caption).foregroundStyle(.secondary)
                        }.monospacedDigit()
                        Spacer(minLength:0)
                        Button(AppL10n.text("p1621f556ca80", source: "정리하기")) { pending=disposition }
                             .disabled(model.working || model.organization.actionsPending || model.organization.actionError != nil || actions.duplicateCount == 0)
                            .buttonStyle(PhotoReviewButtonStyle(prominent:true)).accessibilityIdentifier("organize-apply")
                    }
                }
                if model.organization.actionsPending { Text(AppL10n.text("pb80179a206f8", source: "선택 반영 중…")).font(.caption).foregroundStyle(.secondary) }
                if let error=model.organization.actionError {
                    Text(AppL10n.storedMessage(error)).font(.caption)
                    Button(AppL10n.text("p21ae1e830109", source: "충돌한 선택 확인")) {
                        category = .candidates
                        focusCandidate=model.organizationSelectedCandidates.sorted().first
                    }.buttonStyle(PhotoReviewButtonStyle())
                }
            }
        } else if let receipt=model.organization.receipt {
            VStack(alignment:.leading,spacing:8) {
                if hasResults { Text(AppL10n.storedMessage(model.organizationMessage)).textSelection(.enabled) }
                Text(AppL10n.text("duplicates.receipt", source: "사본 이동 \(receipt.moved)개 · 되돌림 \(receipt.entries.filter { $0.state == .restored }.count)개 · 오류·충돌 \(receipt.failed)개")).font(.caption).foregroundStyle(.secondary)
                if let counts=receipt.scannedFileCounts,counts.count == receipt.roots.count {
                    HStack {
                        Text(AppL10n.text("review.lastScan",source:"마지막 검사한 파일 수" )).font(.caption).foregroundStyle(.secondary)
                        ForEach(counts.indices,id:\.self) { root in
                            Text("\(root == 0 ? OrganizationInputLanguage.current[.reference] : OrganizationInputLanguage.current[.comparison]): \(counts[root].formatted())").font(.caption)
                        }
                    }
                }
                if let folders=receipt.folderCleanup {
                    Text(AppL10n.text("review.folderSummary",source:"빈 폴더 휴지통 이동 \(folders.filter{$0.state == .trashed}.count)개 · 보류·오류 \(folders.filter{$0.state == .failed || $0.state == .captured}.count)개")).font(.caption)
                    ForEach(folders.indices.filter { folders[$0].state == .captured || folders[$0].state == .failed },id:\.self) { i in
                        if let error=folders[i].error {
                            Text(folders[i].path+" · "+AppL10n.storedMessage(error)).font(.caption).textSelection(.enabled)
                        }
                        if receipt.roots.indices.contains(folders[i].root) {
                            Button(AppL10n.text("review.pendingFolderLocation",source:"보류한 폴더 위치 확인")+" · "+folders[i].path) {
                                NSWorkspace.shared.activateFileViewerSelecting([receipt.roots[folders[i].root].appendingPathComponent(folders[i].capturePath)])
                            }.font(.caption)
                        }
                    }
                }
                if receipt.entries.contains(where: { $0.state == .waiting || $0.state == .copied }) {
                    Text(receipt.recoverySummary).font(.caption).foregroundStyle(.secondary)
                }
                let pendingCount=receipt.entries.filter { $0.state == .planned || $0.state == .running || $0.state == .restoring }.count
                if pendingCount > 0 { Text(AppL10n.text("p57b7a6ad6a3f", source: "미완료 \(pendingCount)개 · 파일 상태 확인 후 남은 작업을 진행하세요.")).font(.caption) }
                HStack {
                    Spacer(minLength: 0)
                    if receipt.hasPendingFolderRecovery {
                        Button(AppL10n.text("review.recoverFolders",source:"보류한 폴더 되돌리기")) { Task { await model.recoverOrganizationFolders() } }
                            .disabled(model.working).accessibilityIdentifier("organize-recover-folders")
                    }
                    Button(AppL10n.text("pfa5c2bc40722", source: "보관 위치 열기")) {
                        let url=receipt.trashURL ?? receipt.batch.map { (receipt.archive ?? receipt.roots[0]).appendingPathComponent($0) } ?? receipt.roots[0]
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }.accessibilityIdentifier("organize-open-location")
                    if receipt.restorable {
                        Button(AppL10n.text("duplicates.undo", source: "정리 되돌리기")) { restoreConfirmation=true }.disabled(model.working).buttonStyle(PhotoReviewButtonStyle(prominent: true)).accessibilityIdentifier("organize-restore")
                    } else if receipt.disposition == .trash { Text(AppL10n.text("p3f372d1a9082", source: "휴지통 사본은 Finder에서 복구하세요.")).font(.caption).foregroundStyle(.secondary) }
                }.buttonStyle(PhotoReviewButtonStyle())
                if let error=receipt.error,!receipt.finished { Text(AppL10n.storedMessage(error)).font(.caption).foregroundStyle(.secondary) }
                if !receipt.finished {
                    Button(AppL10n.text("p749a6bacda3d", source: "남은 파일 다시 검사")) { Task { await model.scanOrganization() } }.buttonStyle(PhotoReviewButtonStyle())
                }
            }
        } else {
            Text(AppL10n.text("duplicates.hint", source: "남길 사진은 원래 위치에 유지하고, 선택한 중복 사본만 정리합니다.")).font(.caption).foregroundStyle(.secondary)
        }
    }
    private func confirmationSummary(_ actions: OrganizationActions) -> some View {
        let excluded=Set((model.organizationPlan?.issues ?? []).filter { $0.kind == .readFailed || $0.kind == .accessRequired }.map { "\($0.root):\($0.path)" }).count
        let candidates=model.organizationPlan?.candidates.filter { !model.organizationSelectedCandidates.contains($0.id) }.count ?? 0
        let trash = pending == .trash
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(AppL10n.message("duplicates.summary", arguments: [actions.duplicateCount.formatted()]))
                    .font(.headline)
                Spacer()
                Text(FolderAnalysis.formattedBytes(UInt64(clamping: actions.duplicateBytes))).monospacedDigit()
            }
            Text(AppL10n.message("workspace.excluded", arguments: [excluded.formatted(), candidates.formatted()]))
                .font(.callout).foregroundStyle(WorkspaceColor.muted)
            Divider()
            HStack {
                Text(AppL10n.message("workspace.destination")).font(.callout.bold())
                Spacer()
                if trash {
                    Label(AppL10n.message("pacf27de97b94"), systemImage: "trash").foregroundStyle(WorkspaceColor.danger)
                } else {
                    WorkspaceBadge(AppL10n.message("workspace.restorable"), symbol: "arrow.uturn.backward")
                }
            }
            if let root = model.organization.archiveURL {
                Text(root.appendingPathComponent(PhotoFolderOrganizer.managedDuplicateDirectory).path)
                    .font(.callout.monospaced()).textSelection(.enabled).lineLimit(3).truncationMode(.middle)
            }
        }.workspaceCard()
    }

}

enum PhotoReviewCategory: String, CaseIterable, Sendable {
    case duplicates, candidates, unresolved
    var title: String {
        switch self {
        case .duplicates: AppL10n.text("peabbb14f128d", source: "확실한 중복")
        case .candidates: AppL10n.text("p84dd6e381dca", source: "확인 필요")
        case .unresolved: AppL10n.text("p01e39e387a90", source: "검사 미완료")
        }
    }
}

struct PhotoReviewButtonStyle: ButtonStyle {
    var prominent = false
    var destructive = false
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        let fill = destructive ? WorkspaceColor.danger : WorkspaceColor.accent
        let text = destructive ? WorkspaceColor.onDanger : WorkspaceColor.onAccent
        return configuration.label
            .font(.callout.weight(.semibold))
            .padding(.horizontal, 12).padding(.vertical, 8)
            .foregroundStyle(prominent ? text : WorkspaceColor.ink)
            .background(prominent ? fill : WorkspaceColor.card, in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(prominent ? .clear : WorkspaceColor.line))
            .contentShape(Rectangle())
            .opacity(enabled ? (configuration.isPressed ? 0.7 : 1) : 0.45)
    }
}

struct PhotoReviewCheckbox: View {
    let title: String
    @Binding var isOn: Bool
    init(_ title: String, isOn: Binding<Bool>) { self.title = title; self._isOn = isOn }
    var body: some View {
        Button { isOn.toggle() } label: {
            HStack(spacing: 8) {
                Image(systemName: isOn ? "checkmark.square.fill" : "square").foregroundStyle(WorkspaceColor.accent)
                Text(title)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain)
            .accessibilityLabel(title).accessibilityValue(isOn ? AppL10n.text("p3622ad893c69", source: "선택됨") : AppL10n.text("p1ce617acc8c4", source: "선택 안 됨"))
    }
}

struct PhotoReviewTabs: View {
    @Binding var selection: PhotoReviewCategory
    let counts: [PhotoReviewCategory: Int]
    var body: some View {
        HStack(spacing: 16) {
            ForEach(PhotoReviewCategory.allCases.filter { counts[$0] != nil }, id: \.self) { item in
                Button { selection = item } label: {
                    VStack(spacing: 6) {
                        Text("\(item.title) \((counts[item] ?? 0).formatted())")
                            .fontWeight(selection == item ? .medium : .regular)
                            .foregroundStyle(selection == item ? WorkspaceColor.accent : WorkspaceColor.muted)
                        Rectangle().fill(selection == item ? WorkspaceColor.accent : Color.clear).frame(height: 2)
                    }.fixedSize(horizontal: true, vertical: false)
                }.buttonStyle(.plain).accessibilityIdentifier("review-tab-\(item.rawValue)")
                    .accessibilityValue(selection == item ? AppL10n.text("p3622ad893c69", source: "선택됨") : "")
            }
            Spacer(minLength: 0)
        }.padding(.horizontal, 20).padding(.top, 14)
    }
}

struct PhotoReviewEntry: Identifiable, Sendable {
    let id: String
    let title: String
    let detail: String
    var previewFile:OrganizationFile?=nil
}

struct PhotoReviewList: View {
    let entries: [PhotoReviewEntry]
    let total: Int
    @Binding var page: Int
    @Binding var selected: String?
    var previewRequest:((OrganizationFile)->ComparisonPreviewRequest)?=nil
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(entries) { entry in
                        Button { selected = entry.id } label: {
                            HStack(spacing:8) {
                            if let file=entry.previewFile,let request=previewRequest?(file) {
                                ComparisonPreview(root:request.root,relative:file.path,height:52,request:request,compact:true)
                                    .frame(width:60,height:52).accessibilityHidden(true).allowsHitTesting(false)
                            }
                            VStack(alignment: .leading, spacing: 4) {
                                Text(entry.title).font(.system(size:12)).help(entry.title).lineLimit(2).truncationMode(.middle)
                                Text(AppL10n.storedMessage(entry.detail)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading).padding(10)
                            .background((selected ?? entries.first?.id) == entry.id ? WorkspaceColor.canvas : .clear, in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder((selected ?? entries.first?.id) == entry.id ? WorkspaceColor.accent : .clear))
                            .contentShape(Rectangle())
                        }.buttonStyle(.plain)
                            .accessibilityValue((selected ?? entries.first?.id) == entry.id ? AppL10n.text("p3622ad893c69", source: "선택됨") : "")
                    }
                    if entries.isEmpty {
                        Text(AppL10n.text("p814ab88a7c03", source: "해당 파일이 없습니다.")).foregroundStyle(.secondary).padding(10)
                    }
                }
            }
            if total > 50 {
                VStack(alignment: .leading, spacing: 6) {
                    Text("\(page * 50 + 1)–\(min(total, (page + 1) * 50)) / \(total.formatted())")
                        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    HStack {
                        Button(AppL10n.text("pda7e61c67cc5", source: "이전")) { page -= 1; selected = nil }.disabled(page == 0)
                        Button(AppL10n.text("paef613c6612d", source: "다음")) { page += 1; selected = nil }.disabled((page + 1) * 50 >= total)
                    }.buttonStyle(PhotoReviewButtonStyle())
                }.padding(10)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(ReviewInitialSplitWidth())
    }
}

private struct OrganizationReviewResults: View {
    @ObservedObject var model: PhotoMasterModel
    let plan: PhotoOrganizationPlan
    @Binding var category: PhotoReviewCategory
    @Binding var focusCandidate: String?
    let disposition: DuplicateDisposition
    @State private var filter: OrganizationReviewFilter = .photos
    @State private var selected: String?
    @State private var page = 0
    @State private var filePage = 0
    @State private var query = ""
    @State private var entries: [PhotoReviewEntry] = []
    @State private var total = 0
    @State private var exactPreviewMeta: ComparisonPreviewMetadata?
    @State private var interaction=OrganizationInteractionLatency()
    @State private var publishedQueryID: String?
    // Rows depend on the review selection, not on the pending/ready transition
    // of the cleanup graph. Reproject only once per selection revision.
    private var queryID:String { "\(category.rawValue):\(filter.rawValue):\(query):\(page):\(model.organization.revision):\(model.organization.searchIndex != nil)" }

    var body: some View {
        let duplicateCount = model.organization.searchIndex?.duplicateCount ?? plan.duplicateCount
        WorkspaceSplit {
            WorkspaceSearch(AppL10n.text("pbc79729a0bac", source: "파일명 또는 경로 검색"),text:Binding(get:{query},set:{query=$0; resetList()}))
                .accessibilityIdentifier("organization-search")
            if category == .candidates {
                Picker(AppL10n.text("p2dc5f770be7a", source: "확인할 항목"),selection:Binding(get:{filter},set:{filter=$0; resetList()})) {
                    Text(AppL10n.text("p3c7912a24761", source: "사진 비교 \(plan.candidates.count)쌍")).tag(OrganizationReviewFilter.photos)
                    Text(AppL10n.text("pf58fccb5a7b9", source: "검사 문제 \(plan.issues.count)개")).tag(OrganizationReviewFilter.issues)
                }.pickerStyle(.segmented).labelsHidden()
            }
            PhotoReviewList(entries: entries, total: total, page:Binding(get:{page},set:{ interaction.begin(at:ProcessInfo.processInfo.systemUptime);page=$0 }), selected: $selected,previewRequest:{ model.organization.previewRequest($0,plan:plan) })
        } toolbar: {
            HStack {
                PhotoReviewTabs(selection:$category,counts:[.duplicates:duplicateCount,.candidates:plan.candidates.count+plan.issues.count])
                if category == .candidates {
                    Button(model.organization.visualAnalyzed ? AppL10n.text("pd106efb8ba87", source: "유사 분석 재시도") : AppL10n.text("p53c9fb321523", source: "비슷한 사진도 찾기")) {
                        Task { await model.analyzeOrganizationVisual() }
                    }.buttonStyle(PhotoReviewButtonStyle()).accessibilityIdentifier("organize-visual")
                }
            }.padding(.trailing, 16).padding(.bottom, 6)
        } detail: {
            LazyVStack(alignment: .leading, spacing: 12) {
                if let counts=model.organization.scannedFileCounts,counts.count == plan.roots.count {
                    HStack {
                        ForEach(counts.indices,id:\.self) { root in
                            Text("\(root == 0 ? OrganizationInputLanguage.current[.reference] : OrganizationInputLanguage.current[.comparison]): \(counts[root].formatted())")
                        }
                        Spacer()
                    }.font(.caption).foregroundStyle(WorkspaceColor.muted).accessibilityIdentifier("organize-input-counts")
                }
                if category == .duplicates,duplicateCount == 0,!plan.files.isEmpty {
                    Text(AppL10n.text("review.noDuplicates",source:"파일 검사는 완료됐으며, 내용이 정확히 같은 중복은 없습니다. 사진이 0개라는 뜻은 아닙니다.")).font(.callout).foregroundStyle(.secondary).padding(.horizontal,20)
                }
                if category == .candidates {
                    if !model.organization.visualAnalyzed {
                        Text(AppL10n.text("pe83d96265c88", source: "비슷한 사진 분석은 아직 실행하지 않았습니다. 기본 검사는 완료됐습니다.")).font(.caption).foregroundStyle(.secondary)
                    }
                    if model.organization.actionError != nil {
                        ScrollView(.horizontal) {
                            HStack {
                                ForEach(plan.candidates.filter { model.organizationSelectedCandidates.contains($0.id) }) { pair in
                                    Button(pair.duplicate.displayLabel) { focusCandidate=pair.id; revealCandidate(pair.id) }.buttonStyle(PhotoReviewButtonStyle())
                                }
                            }
                        }.padding(.horizontal,20).accessibilityLabel(AppL10n.text("pe042970bcedb", source: "충돌 확인이 필요한 승인 후보"))
                    }
                }
                detail
            }
        }
        .accessibilityIdentifier("organization-inline-results")
        .disabled(model.working)
         .task(id:queryID) {
            let requestedID=queryID
            guard publishedQueryID != requestedID else { return }
            let requested=ProcessInfo.processInfo.systemUptime,interactionToken=interaction.token
            let selection=model.organization.review,actions=model.organization.actionsSnapshot,index=model.organization.searchIndex,filter=query,section=category,requestedPage=page,reviewFilter=self.filter
            let result=await Task.detached(priority:.userInitiated) {
                autoreleasepool { OrganizationReviewProjection.page(plan:plan,review:selection,actions:actions,category:section,query:filter,page:requestedPage,index:index,filter:reviewFilter) }
            }.value
            guard !Task.isCancelled,queryID == requestedID else { return }
            entries=result.entries; total=result.total; page=result.page
            publishedQueryID=requestedID
            let published=ProcessInfo.processInfo.systemUptime
            OrganizationPerformance.recorder.record("ui.results.task-to-publish",seconds:published-requested,force:true)
            if let latency=interaction.finish(token:interactionToken,at:published) {
                OrganizationPerformance.recorder.record("ui.results.publish",seconds:latency,force:true)
            }
            if let selected,!entries.contains(where:{ $0.id == selected }) { self.selected=nil }
        }
        .onAppear { if plan.candidates.isEmpty && !plan.issues.isEmpty { filter = .issues } }
        .onChange(of:focusCandidate) { _, id in if let id { revealCandidate(id) } }
        .onChange(of:category) {
            if let id=focusCandidate, category == .candidates { revealCandidate(id) }
            else {
                resetList()
                if category == .candidates { filter = plan.candidates.isEmpty && !plan.issues.isEmpty ? .issues : .photos }
            }
        }
        .onChange(of:selected) { filePage=0; exactPreviewMeta=nil }
    }

    // Exact-group matching searches every member. A keeper swap cannot
    // change the matching groups, their ordering, or the page boundaries.
    private func chooseKeeper(_ group: OrganizationGroup, fileID: String) {
        let current=queryID
        model.organization.updateExactKeeper(group.id,keeper:fileID)
        guard current != queryID, publishedQueryID == current, category == .duplicates,
              !model.organization.actionsPending, model.organization.actionError == nil,
              model.organization.review.keepers[group.id] == fileID,
              let file=group.files.first(where: { $0.id == fileID }),
              let row=entries.firstIndex(where: { $0.id == group.id }) else { return }
        let started=ProcessInfo.processInfo.systemUptime
        entries[row]=PhotoReviewEntry(id:group.id,title:file.displayLabel,detail:entries[row].detail,previewFile:file)
        publishedQueryID=queryID
        OrganizationPerformance.recorder.record("ui.results.keeper-row",
            seconds:ProcessInfo.processInfo.systemUptime-started,force:true)
    }

    @ViewBuilder private var detail: some View {
        let id = selected ?? entries.first?.id
        switch category {
        case .duplicates:
            if let id, let group=model.organization.searchIndex?.group(id,plan:plan) ?? plan.groups.first(where:{ $0.id == id }) {
                let matched=group.files.filter { query.isEmpty || $0.displayLabel.localizedStandardContains(query) || (plan.roots[$0.root].path+"/"+$0.path).localizedStandardContains(query) }
                let displayed=Array(matched.dropFirst(filePage*50).prefix(50))
                let keeper = model.organizationKeepers[group.id] ?? group.keeper.id
                let keeperFile = group.files.first(where: { $0.id == keeper }) ?? group.keeper
                HStack {
                    Text(AppL10n.message(group.containsOrigin ? "personal.exact" : "personal.comparison")).font(.title3.bold())
                    if keeper != group.keeper.id {
                        WorkspaceBadge(AppL10n.message("workspace.changed"), symbol: "checkmark.circle.fill")
                    }
                    Spacer()
                    PhotoReviewCheckbox(AppL10n.message(group.containsOrigin ? "pe2b955f682aa" : "personal.approve"), isOn: Binding(
                        get:{model.organization.review.selectedGroups.contains(group.id)},
                        set:{model.organization.updateExactGroup(group.id,selected:$0)}))
                        .disabled(!model.organization.canSelect(group))
                        .accessibilityIdentifier(group.containsOrigin ? "personal-reference-selection" : "personal-target-approval")
                }
                Text(AppL10n.message(group.containsOrigin ? "personal.protectedHint" : "personal.approveHint")).font(.caption).foregroundStyle(.secondary)
                VStack(alignment:.center,spacing:8) {
                    ComparisonPreview(
                        root:plan.roots[keeperFile.root],
                        relative:keeperFile.path,
                        height:165,
                        request:model.organization.previewRequest(keeperFile,plan:plan),
                        onMetadata:{ exactPreviewMeta = $0 }
                    )
                    PhotoMetadataBadges(metadata: exactPreviewMeta, fileSize: keeperFile.size)
                }
                .padding(12)
                .frame(maxWidth:.infinity)
                .background(WorkspaceColor.card, in: RoundedRectangle(cornerRadius: 12))
                Picker(AppL10n.text("p5cef72db72ce", source: "남길 원본"), selection: Binding(get: { model.organizationKeepers[group.id] ?? group.keeper.id },
                                                      set: { chooseKeeper(group,fileID:$0) })) {
                    ForEach(displayed) { Text($0.displayLabel).tag($0.id) }
                    if !displayed.contains(where:{ $0.id == keeper }),let kept=group.files.first(where:{ $0.id == keeper }) { Text(kept.displayLabel).tag(kept.id) }
                }.pickerStyle(.menu).disabled(group.containsOrigin)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 310), spacing: 12, alignment: .top)], spacing: 12) {
                    ForEach(displayed) { file in
                        let isKeeper = file.id == keeper
                        let locked = model.organization.readOnlyRoots.contains(file.root)
                        HStack(alignment:.top,spacing:10) {
                            Button {
                                chooseKeeper(group,fileID:file.id)
                            } label: {
                                Image(systemName: isKeeper ? "largecircle.fill.circle" : "circle")
                                    .font(.system(size: 15))
                                    .foregroundStyle(isKeeper ? WorkspaceColor.accent : WorkspaceColor.muted)
                            }
                            .buttonStyle(.plain)
                            .disabled(group.containsOrigin)
                            .padding(.top, 6)
                            .accessibilityLabel(AppL10n.text("review.keepThisLocation", source: "이 위치 남기기"))
                            .accessibilityValue(isKeeper ? AppL10n.text("p3622ad893c69", source: "선택됨") : AppL10n.text("p1ce617acc8c4", source: "선택 안 됨"))
                            VStack(alignment:.leading,spacing:6) {
                                fileMetadata(file, keeper: isKeeper, moving: model.organization.actionsSnapshot?.duplicateIDs.contains(file.id) == true && !model.organization.actionsPending)
                                if locked {
                                    Label(AppL10n.message("personal.readOnly"),systemImage:"lock.fill").font(.caption)
                                } else if group.containsOrigin && model.organization.review.selectedGroups.contains(group.id) {
                                    PhotoReviewCheckbox(AppL10n.message("personal.include"),isOn:Binding(
                                        get:{ model.organization.review.retainedCopies?.contains(file.id) != true },
                                        set:{ model.organization.updateRetainedCopy(file,retained:!$0) }))
                                }
                            }
                        }.workspaceCard(selected: isKeeper, padding: 12)
                    }
                }
                if matched.count > 50 {
                    HStack {
                        Button(AppL10n.text("p678a61942daa", source: "이전 사본")) { filePage-=1 }.disabled(filePage == 0)
                        Text("\(filePage*50+1)–\(min(matched.count,(filePage+1)*50)) / \(matched.count)").font(.caption)
                        Button(AppL10n.text("pd133ca78f606", source: "다음 사본")) { filePage+=1 }.disabled((filePage+1)*50 >= matched.count)
                    }.buttonStyle(PhotoReviewButtonStyle())
                }
            }
        case .candidates:
            if let pair = model.organization.searchIndex?.candidate(id,plan:plan) ?? plan.candidates.first(where: { $0.id == id }) {
                OrganizationPhotoComparisonView(controller:model.organization,plan:plan,pair:pair,disposition:disposition,onRelatedCandidate:{ id in focusCandidate=id; revealCandidate(id) })
                    .id(pair.id+":"+pair.keeper.digest+":"+pair.duplicate.digest)
            } else if let issue=plan.issues.first(where:{ "issue:"+$0.id == id }) {
                Text(issue.kind.title).font(.headline)
                Text(issue.displayLabel).font(.system(size:12)).textSelection(.enabled)
                Text(AppL10n.storedMessage(issue.detail)).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                if issue.kind == .readFailed { Text(AppL10n.text("pcdc42938eb4a", source: "원본 내용을 확인하지 못해 처리에서 제외했습니다.")).font(.caption) }
                else { Text(AppL10n.text("pcf548be67b5b", source: "동일 파일 검증 결과에 따른 처리 계획은 유지됩니다.")).font(.caption) }
                Button(AppL10n.text("pe5c681fe2c4a", source: "Finder에서 보기")) { NSWorkspace.shared.activateFileViewerSelecting([plan.roots[issue.root].appendingPathComponent(issue.path)]) }
                    .buttonStyle(PhotoReviewButtonStyle())
                if issue.retryable {
                    Button(AppL10n.text("p1d9e7fda2b3a", source: "재시도")) { Task { if issue.stage == "visual" { await model.analyzeOrganizationVisual() } else { await model.scanOrganization(resume:true) } } }
                        .buttonStyle(PhotoReviewButtonStyle())
                }
            }
        case .unresolved:
            if let file = plan.unresolved.first(where: { $0.id == id }) {
                Text(AppL10n.text("p30dce9fffe85", source: "유사도 확인 미완료")).font(.headline)
                Text(AppL10n.text("pde181d7da24c", source: "동일 파일 검사는 끝났지만 유사도는 확인하지 못했습니다."))
                    .font(.caption).foregroundStyle(.secondary)
                fileMetadata(file, keeper: nil, moving: false)
            }
        }
    }

    private func fileMetadata(_ file: OrganizationFile, keeper: Bool?, moving: Bool) -> some View {
        let url = plan.roots[file.root].appendingPathComponent(file.path)
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                if keeper == nil {
                    Text(AppL10n.message("p49a9c2ae783d")).font(.caption.bold())
                } else if keeper == true {
                    WorkspaceBadge(AppL10n.message("p5cef72db72ce"), symbol: "checkmark.circle.fill")
                } else if moving {
                    WorkspaceBadge(AppL10n.message("p3efcc306a767"), symbol: "folder.badge.plus", warning: true)
                } else {
                    Text(AppL10n.message("peb7c54a9aada")).font(.caption.bold())
                }
                Spacer()
                Button(AppL10n.text("pe5c681fe2c4a", source: "Finder에서 보기")) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                    .font(.caption).buttonStyle(PhotoReviewButtonStyle())
            }
            Text(file.displayLabel).font(.callout.bold()).help(file.displayLabel).textSelection(.enabled).lineLimit(3).truncationMode(.middle)
            Text(url.deletingLastPathComponent().path).font(.caption.monospaced()).foregroundStyle(WorkspaceColor.muted)
                .textSelection(.enabled).lineLimit(2).truncationMode(.middle).help(url.path)
            Text(AppL10n.text("pf52014fd6f7e", source: "생성일 \(AppL10n.date(file.date)) · \(FolderAnalysis.formattedBytes(UInt64(clamping: file.size)))"))
                .font(.caption).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func resetList() { interaction.begin(at:ProcessInfo.processInfo.systemUptime); selected=nil; page=0; filePage=0; entries=[]; publishedQueryID=nil; focusCandidate=nil }

    private func revealCandidate(_ id: String) {
        interaction.begin(at:ProcessInfo.processInfo.systemUptime)
        filter = .photos
        // A direct jump intentionally clears search so the requested pair is reachable.
        query=""
        if let index=plan.candidates.firstIndex(where:{ $0.id == id }) { page=index/50; selected=id; filePage=0 }
    }

    private func membership(_ id: String, in selection: Binding<Set<String>>) -> Binding<Bool> {
        Binding(get: { selection.wrappedValue.contains(id) }, set: { checked in
            if checked { selection.wrappedValue.insert(id) }
            else { selection.wrappedValue.remove(id) }
        })
    }
}

/// Apply the initial divider once; subsequent user resizing remains native.
private struct ReviewInitialSplitWidth: NSViewRepresentable {
    final class Probe: NSView {
        private var positioned = false
        override func layout() {
            super.layout()
            guard !positioned else { return }
            var ancestor = superview
            while let view = ancestor {
                if let split = view as? NSSplitView, split.isVertical, split.bounds.width > 600 {
                    positioned = true
                    DispatchQueue.main.async { [weak split] in split?.setPosition(250, ofDividerAt: 0) }
                    return
                }
                ancestor = view.superview
            }
        }
    }
    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) {}
}
