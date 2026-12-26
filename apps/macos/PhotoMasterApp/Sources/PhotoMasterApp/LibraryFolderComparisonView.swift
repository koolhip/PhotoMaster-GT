import PhotoMasterLocalization
import SwiftUI
import AppKit

struct LibraryFolderComparisonView: View {
    let report: LibraryFolderComparisonReport
    let onVisual: () -> Void
    @State private var category: LibraryFolderCategory = .inLibrary
    @State private var query = ""
    @State private var page = 0
    @State private var selected: String?
    @State private var entries: [PhotoReviewEntry] = []
    @State private var total = 0
    private var queryID: String { "\(report.id):\(category.rawValue):\(query):\(page)" }
    var body: some View {
        WorkspaceSplit {
            WorkspaceSearch(AppL10n.text("pbc79729a0bac", source: "파일명 또는 경로 검색"),text:$query)
            Button(report.visualAnalyzed ? AppL10n.text("p18ad87f121d0", source: "유사 분석 다시 실행") : AppL10n.text("p53c9fb321523", source: "비슷한 사진도 찾기"),action:onVisual).buttonStyle(PhotoReviewButtonStyle())
            PhotoReviewList(entries:entries,total:total,page:$page,selected:$selected)
        } toolbar: {
            HStack(spacing:12) {
                ForEach(LibraryFolderCategory.allCases,id:\.self) { section in
                    Button { category=section } label: {
                        VStack(spacing:6) {
                            Text("\(section.title) \(report.count(section))").fontWeight(category == section ? .semibold : .regular)
                            Rectangle().fill(category == section ? WorkspaceColor.accent : .clear).frame(height:2)
                        }
                    }.buttonStyle(.plain).accessibilityAddTraits(category == section ? .isSelected : [])
                }
                Spacer(minLength:0)
            }.padding(.horizontal,16).padding(.top, 14)
        } detail: {
            VStack(alignment: .leading, spacing: 12) {
                Text(AppL10n.text("pea19bd9d11e7", source: "검사한 보관함 항목 \(report.library.inspected.formatted())개 · 폴더 파일 \(report.folder.files.count.formatted())개 · 폴더 검사 문제 \(report.folder.issues.count.formatted())개"))
                    .font(.caption).foregroundStyle(.secondary)
                if !report.visualAnalyzed { Text(AppL10n.text("p48b7b3c7f226", source: "파일 내용 비교를 마쳤습니다. 비슷한 사진 분석은 아직 실행하지 않았습니다.")).font(.caption).foregroundStyle(.secondary) }
                if report.library.access != .full || report.library.items.contains(where: { $0.resources == nil }) {
                    Text(AppL10n.text("p1fbeeb97316b", source: "보관함 일부를 읽지 못했습니다. 일치하는 파일이 없는 항목은 ‘확인 불가’에서 확인하세요.")).font(.caption)
                }
                if report.visualSearchLimited { Text(AppL10n.text("p96d570ea8469", source: "유사 후보가 많은 구간은 일부만 비교했습니다.")).font(.caption) }
                if !report.folder.skippedLibraries.isEmpty {
                    Text(AppL10n.text("p08ec5bab91b8", source: "비교 폴더 안의 사진 보관함 \(report.folder.skippedLibraries.count)개는 제외했습니다. 보관함 내부는 폴더 파일로 읽지 않습니다.")).font(.caption)
                }
                detail
            }
        }
        .accessibilityIdentifier("library-folder-results")
        .task(id:queryID) {
            let category=category, query=query, page=page
            let result=await Task.detached(priority:.userInitiated) { report.page(category:category,query:query,page:page) }.value
            guard !Task.isCancelled else { return }
            entries=result.entries; total=result.total; self.page=result.page
        }
        .onChange(of:category) { page=0; selected=nil; entries=[] }
        .onChange(of:query) { page=0; selected=nil }
    }
    @ViewBuilder private var detail: some View {
        if let entry=report.entry(selected ?? entries.first?.id) {
            VStack(alignment:.leading,spacing:14) {
                HStack {
                    Text(entry.category.title).font(.title3.bold())
                    Spacer()
                    WorkspaceBadge(AppL10n.message("workspace.readOnly"), symbol: "eye")
                }
                Text(AppL10n.storedMessage(entry.detail)).font(.callout).foregroundStyle(.secondary)
                if entry.category == .similar, let file=entry.file, let candidate=entry.candidate {
                    PhotoPairLayout {
                        VStack(alignment:.leading,spacing:8) {
                            Text(AppL10n.text("pc2d8f40d6d1e", source: "일반 사진 폴더")).font(.caption)
                            ComparisonPreview(root:report.folder.roots[0],relative:file.path,height:220,request:preview(file)).id(report.id.uuidString+file.id)
                            fileMetadata(entry)
                    }.workspaceCard()
                        VStack(alignment:.leading,spacing:8) {
                            Text(AppL10n.text("pc2da230f3a5a", source: "사진 앱 보관함")).font(.caption)
                            LibraryThumbnailView(id:candidate.id).frame(height:220).id(candidate.id)
                            Text(candidate.filename).font(.system(size:12)).help(candidate.filename)
                    }.workspaceCard()
                    }
                } else {
                    fileMetadata(entry)
                    if let match=entry.match {
                        Divider()
                        Text(AppL10n.text("pd8bc25aa9040", source: "보관함의 일치 리소스 · \(match.roleLabel)")).font(.caption).fontWeight(.medium)
                        Text(match.item.descriptors.indices.contains(match.resourceIndex) ? match.item.descriptors[match.resourceIndex].filename : match.item.filename)
                            .font(.system(size:12)).textSelection(.enabled)
                        Text(entry.byteVerified ? AppL10n.text("pb007c5de9273", source: "SHA-256 · 크기 · 실제 바이트 비교 완료") : AppL10n.text("p667723d1e351", source: "파일 내용 검증 미완료")).font(.caption).foregroundStyle(.secondary)
                        Text(AppL10n.text("p9e579881df52", source: "이 파일 하나가 일치한다는 뜻입니다. 편집본·Live Photo 영상 등 보관함 항목 전체를 대체한다는 뜻은 아닙니다.")).font(.caption).foregroundStyle(.secondary)
                    }
                }
                if entry.category == .folderOnly { Text(AppL10n.text("pa6d74768ca63", source: "‘폴더에만 있음’은 파일 내용 기준입니다. 보정·크롭된 사진은 추가 유사 분석에서 확인할 수 있습니다.")).font(.caption).foregroundStyle(.secondary) }
                Text(AppL10n.text("p48309fdd561a", source: "비교 결과는 읽기 전용입니다. 사진을 가져오거나 이동·삭제하지 않습니다.")).font(.caption).foregroundStyle(.secondary)
            }
        } else { Text(AppL10n.text("p83ccabfc7b59", source: "해당 항목이 없습니다.")).foregroundStyle(.secondary) }
    }
    private func fileMetadata(_ entry: LibraryFolderEntry) -> some View {
        VStack(alignment:.leading,spacing:6) {
            Text((entry.path as NSString).lastPathComponent).font(.system(size:12)).lineLimit(2).truncationMode(.middle).help(entry.path)
            Text(entry.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            if let file=entry.file { Text(FolderAnalysis.formattedBytes(UInt64(clamping:file.size))).font(.caption).foregroundStyle(.secondary) }
            Button(AppL10n.text("pe5c681fe2c4a", source: "Finder에서 보기")) { NSWorkspace.shared.activateFileViewerSelecting([report.folder.roots[0].appendingPathComponent(entry.path)]) }.buttonStyle(PhotoReviewButtonStyle())
        }
    }
    private func preview(_ file: OrganizationFile) -> ComparisonPreviewRequest {
        .init(sessionID:report.id,root:report.folder.roots[0],rootIdentity:report.folder.rootIDs[0],file:file,
              helper:Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/PhotoMasterPreviewHelper.app/Contents/MacOS/PhotoMasterPreviewHelper"))
    }
}
