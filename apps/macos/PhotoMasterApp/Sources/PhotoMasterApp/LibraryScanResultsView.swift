import PhotoMasterLocalization
import SwiftUI
import AppKit
import PhotoKitBridge

struct LibraryScanResultsView: View {
    let report: LibraryScanReport
    let onRetry: () -> Void
    var onVisual: () -> Void = {}
    @State private var filter: OrganizationReviewFilter = .photos
    @State private var category: PhotoReviewCategory = .duplicates
    @State private var selected: String?
    @State private var page = 0
    @State private var filePage = 0
    @State private var keepers: [String: String] = [:]
    @State private var query=""
    @State private var entries:[PhotoReviewEntry]=[]
    @State private var total=0
    private var queryID:String { "\(category.rawValue):\(filter.rawValue):\(query):\(page):\(report.inspected):\(report.candidates.count):\(report.unresolved.count)" }

    var body: some View {
        WorkspaceSplit {
            WorkspaceSearch(AppL10n.text("p7431badf6143", source: "파일명 검색"),text:$query)
            if category == .candidates {
                Picker(AppL10n.text("p2dc5f770be7a", source: "확인할 항목"),selection:$filter) {
                    Text(AppL10n.text("p3c7912a24761", source: "사진 비교 \(report.candidates.count)쌍")).tag(OrganizationReviewFilter.photos)
                    Text(AppL10n.text("pf58fccb5a7b9", source: "검사 문제 \(report.unresolved.count)개")).tag(OrganizationReviewFilter.issues)
                }.pickerStyle(.segmented).labelsHidden()
            }
            if category == .candidates && filter == .issues && !report.unresolved.isEmpty {
                Button(AppL10n.text("pf8193d4a2b7e", source: "원본 읽기 재시도"), action: onRetry)
                    .buttonStyle(PhotoReviewButtonStyle()).padding(.horizontal,20)
            }
            PhotoReviewList(entries: entries, total: total, page: $page, selected: $selected)
        } toolbar: {
            HStack {
                PhotoReviewTabs(selection:$category,counts:[.duplicates:report.duplicateCount,.candidates:report.candidates.count+report.unresolved.count])
                if category == .candidates {
                    Button(report.visualAnalyzed ? AppL10n.text("pd106efb8ba87", source: "유사 분석 재시도") : AppL10n.text("p53c9fb321523", source: "비슷한 사진도 찾기"),action:onVisual).buttonStyle(PhotoReviewButtonStyle())
                } else {
                    WorkspaceBadge(AppL10n.message("workspace.readOnly"), symbol: "eye")
                }
            }.padding(.trailing, 16).padding(.bottom, 6)
        } detail: {
            VStack(alignment: .leading, spacing: 14) {
                if category == .candidates {
                    if !report.visualAnalyzed { Text(AppL10n.text("p06fff7edf44b", source: "비슷한 사진 분석은 아직 실행하지 않았습니다.")).font(.caption).foregroundStyle(.secondary) }
                }
                if report.access == .limited {
                    Text(AppL10n.text("paf449ec34620", source: "허용된 사진만 검사했습니다. 전체 보관함 결과가 아닙니다."))
                        .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 20)
                }
                detail
            }
        }
        .accessibilityIdentifier("library-scan-results")
        .task(id:queryID) {
            let filter=query,section=category,requestedPage=page,reviewFilter=self.filter
            let result=await Task.detached(priority:.userInitiated) {
                LibraryReviewProjection.page(report:report,category:section,filter:reviewFilter,query:filter,page:requestedPage)
            }.value
            guard !Task.isCancelled else { return }
            entries=result.entries; total=result.total; page=result.page
        }
        .onAppear { if report.candidates.isEmpty && !report.unresolved.isEmpty { filter = .issues } }
        .onChange(of:filter) { selected=nil; page=0; filePage=0; entries=[] }
        .onChange(of:category) { selected=nil; page=0; filePage=0; entries=[]; if category == .candidates { filter = report.candidates.isEmpty && !report.unresolved.isEmpty ? .issues : .photos } }
        .onChange(of:query) { selected=nil; page=0; filePage=0 }
        .onChange(of:selected) { filePage=0 }
    }

    @ViewBuilder private var detail: some View {
        let id = selected ?? entries.first?.id
        switch category {
        case .duplicates:
            if let group=report.groups.first(where:{ $0.id == id }) {
                let matched=group.files.filter { query.isEmpty || $0.filename.localizedStandardContains(query) }
                let visible=Array(matched.dropFirst(filePage*50).prefix(50))
                let keeper=keepers[group.id] ?? group.id
                Text(AppL10n.text("pf38f92e3cefc", source: "모든 리소스가 일치하는 중복")).font(.title3.bold())
                Text(AppL10n.text("pfad4dd9269b5", source: "원본·편집본·Live Photo 영상까지 크기와 내용이 같은 항목입니다."))
                    .font(.caption).foregroundStyle(.secondary)
                Picker(AppL10n.text("p299a232d998b", source: "남길 원본 제안"), selection: Binding(get: { keepers[group.id] ?? group.id },
                                                       set: { keepers[group.id] = $0 })) {
                    ForEach(visible) { Text($0.filename+" · "+date($0)).tag($0.id) }
                    if !visible.contains(where:{ $0.id == keeper }),let kept=group.files.first(where:{ $0.id == keeper }) { Text(kept.filename).tag(kept.id) }
                }.pickerStyle(.menu)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 310), spacing: 12, alignment: .top)], spacing: 12) {
                    ForEach(visible) { file in
                        metadata(file, role: file.id == keeper ? AppL10n.text("p4910bd222880", source: "✓ 남길 원본 제안") : AppL10n.text("peb7c54a9aada", source: "중복 사본"))
                            .workspaceCard(selected: file.id == keeper, padding: 14)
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
            if let pair = report.candidates.first(where: { $0.id == id }) {
                Text(AppL10n.text("p558eacf17751", source: "비슷한 사진 · 직접 확인")).font(.headline)
                Text(AppL10n.text("p7035226f81a8", source: "미리보기의 구조·색상·비율이 비슷한 후보입니다. 원본이 같은지는 직접 확인하세요."))
                    .font(.caption).foregroundStyle(.secondary)
                if report.visualSearchLimited {
                    Text(AppL10n.text("p2825c5ef2e76", source: "후보가 많은 구간은 일부만 비교했습니다.")).font(.caption).foregroundStyle(.secondary)
                }
                PhotoPairLayout { preview(pair.first); preview(pair.second) }
            } else if let file=report.unresolved.first(where:{ "issue:"+$0.id == id }) {
                Text(file.resources == nil ? AppL10n.text("p2ea7f3fc33b2", source: "원본 읽기 미완료") : AppL10n.text("pf9934ad852eb", source: "미리보기 분석 미완료")).font(.headline)
                metadata(file,role:AppL10n.text("p84dd6e381dca", source: "확인 필요"))
                Text(AppL10n.storedMessage(file.issue ?? "")).font(.callout).foregroundStyle(.secondary)
            }
        case .unresolved:
            if let file = report.unresolved.first(where: { $0.id == id }) {
                Text(AppL10n.text("p01e39e387a90", source: "검사 미완료")).font(.headline)
                metadata(file, role: AppL10n.text("p49a9c2ae783d", source: "직접 확인 필요"))
                Text(AppL10n.storedMessage(file.issue ?? "")).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func date(_ file: LibraryScanItem) -> String {
        file.date.map { AppL10n.date($0) } ?? AppL10n.text("pd3dc8ce7ddb8", source: "촬영일 없음")
    }
    private func metadata(_ file: LibraryScanItem, role: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(role).font(.caption).fontWeight(.medium)
            Text(file.filename).font(.system(size:12)).help(file.filename).textSelection(.enabled).lineLimit(3)
            Text(AppL10n.text("p187853e9476c", source: "위치 · 시스템 사진 보관함")).font(.caption).foregroundStyle(.secondary)
            Text(date(file)).font(.caption).foregroundStyle(.secondary)
            Text(file.resources == nil ? AppL10n.text("p2636e8af5e0c", source: "원본 크기 확인 미완료") : ByteCountFormatter.string(fromByteCount: Int64(clamping: file.bytes), countStyle: .file))
                .font(.caption).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    private func preview(_ file: LibraryScanItem) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            LibraryThumbnailView(id: file.id).frame(height: 228).id(file.id)
            metadata(file, role: AppL10n.text("p8d55d3ce1c71", source: "비교할 사진"))
        }.workspaceCard()
    }
}

struct LibraryThumbnailView: View {
    let id: String
    @State private var image: NSImage?
    @State private var loading = true
    var body: some View {
        Group {
            if let image { Image(nsImage: image).resizable().scaledToFit() }
            else if loading { ProgressView().controlSize(.small) }
            else { Text(AppL10n.text("pc7fd095b9c17", source: "미리보기 없음")).font(.caption).foregroundStyle(.secondary) }
        }.task(id: id) {
            loading = true; image = nil
            do {
                let data = try await LibraryThumbnail.data(id: id)
                try Task.checkCancellation()
                image = data.flatMap(NSImage.init(data:)); loading = false
            } catch { if !Task.isCancelled { image = nil; loading = false } }
        }.onDisappear { image = nil; loading = false }
    }
}
