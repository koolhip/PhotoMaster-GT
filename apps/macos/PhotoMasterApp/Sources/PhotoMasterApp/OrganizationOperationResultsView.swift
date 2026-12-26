import PhotoMasterLocalization
import SwiftUI
import AppKit

struct OrganizationOperationResultsView: View {
    let receipt: OrganizationOperationReceipt
    @State private var query=""
    @State private var page=0
    @State private var selected:String?
    @State private var entries:[PhotoReviewEntry]=[]
    @State private var total=0
    private var queryID:String { "\(receipt.id):\(query):\(page):\(receipt.entries.filter { [.restored, .waiting, .conflict, .copied].contains($0.state) }.count)" }
    var body: some View {
        WorkspaceSplit {
            WorkspaceSearch(AppL10n.text("pbc79729a0bac", source: "파일명 또는 경로 검색"),text:$query)
            PhotoReviewList(entries:entries,total:total,page:$page,selected:$selected)
        } toolbar: {
            HStack {
                Text(receipt.finished ? AppL10n.text("pa67c3f7b7c30", source: "처리 기록") : AppL10n.text("p6e73fdc5c976", source: "완료한 파일과 남은 파일")).font(.headline).padding(.horizontal,20)
                if receipt.restorable {
                    WorkspaceBadge(AppL10n.message("workspace.restorable"), symbol: "arrow.uturn.backward")
                }
                Spacer()
            }.padding(.vertical, 14)
        } detail: {
            if let entry=receipt.entries.first(where:{ $0.id == (selected ?? entries.first?.id) }) {
                VStack(alignment:.leading,spacing:12) {
                    Text(Self.status(entry)).font(.title2.bold())
                    Text(entry.source.displayLabel).font(.system(size:12)).textSelection(.enabled)
                    VStack(alignment: .leading, spacing: 8) {
                        Text(AppL10n.text("p69551ef0e047", source: "원래 위치")).font(.caption).foregroundStyle(.secondary)
                        Text(receipt.roots[entry.source.root].appendingPathComponent(entry.source.path).path).textSelection(.enabled)
                    }.font(.callout.monospaced()).workspaceCard()
                    if !entry.destination.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(entry.kind == .imported ? AppL10n.text("p8afc74f849c4", source: "O 복사 위치") : AppL10n.text("p1e28dabfab8e", source: "보관 위치")).font(.caption).foregroundStyle(.secondary)
                            Text(location(entry).path).textSelection(.enabled)
                        }.font(.callout.monospaced()).workspaceCard()
                    }
                    if entry.state == .copied, let folder=entry.recoveryFolder, let copy=entry.restoredResult {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(AppL10n.text("archive.recovered.path", source: "별도 복사 위치")).font(.caption).foregroundStyle(.secondary)
                            Text(folder.appendingPathComponent(copy.path).path).textSelection(.enabled)
                        }.font(.callout.monospaced()).workspaceCard()
                    }
                    if let error=entry.error { Text(AppL10n.storedMessage(error)).textSelection(.enabled) }
                    if entry.kind == .imported { Text(AppL10n.text("p5525c7a3f61a", source: "T 원본과 O에 가져온 사진은 유지합니다.")).font(.caption).foregroundStyle(.secondary) }
                    if receipt.disposition == .trash,entry.kind == .moved { Text(AppL10n.text("p3f372d1a9082", source: "휴지통 사본은 Finder에서 복구하세요.")).font(.caption).foregroundStyle(.secondary) }
                }
            }
        }
        .task(id:queryID) {
            let source=receipt.entries,filter=query,requestedPage=page
            let result=await Task.detached { () -> ([PhotoReviewEntry],Int,Int) in
                let matched=source.filter { filter.isEmpty || $0.source.displayLabel.localizedStandardContains(filter) || $0.destination.localizedStandardContains(filter) }
                let current=min(max(0,requestedPage),max(0,(matched.count-1)/50))
                return (matched.dropFirst(current*50).prefix(50).map { .init(id:$0.id,title:$0.source.displayLabel,detail:Self.status($0)) },matched.count,current)
            }.value
            guard !Task.isCancelled else { return }
            entries=result.0; total=result.1; page=result.2
        }
        .onChange(of:query) { page=0; selected=nil }
        .accessibilityIdentifier("organization-operation-results")
    }
    nonisolated private static func status(_ entry:OrganizationOperationEntry) -> String {
        switch entry.state {
        case .planned: AppL10n.text("p0defc56c493d", source: "미처리")
        case .running: AppL10n.text("p772607da5d89", source: "중단된 처리 · 파일 상태 확인 필요")
        case .completed: entry.kind == .imported ? AppL10n.text("p9845d219230c", source: "O 복사 완료") : AppL10n.text("pebb07e41eaf4", source: "사본 보관 완료")
        case .failed: AppL10n.text("p3be57f2ffba8", source: "처리 실패 · 확인 필요")
        case .restoring: AppL10n.text("pf7287703c722", source: "중단된 복원 · 파일 상태 확인 필요")
        case .restored: AppL10n.text("p9e818bce1f19", source: "원래 위치로 복원 완료")
        case .waiting: AppL10n.text("archive.waiting", source: "연결 대기")
        case .copied: AppL10n.text("archive.copied", source: "별도 복사 완료")
        case .conflict: AppL10n.text("pbe03d666beb5", source: "복원 보류 · 충돌 또는 오류")
        }
    }
    private func location(_ entry:OrganizationOperationEntry) -> URL {
        if entry.kind == .moved,let trash=receipt.trashURL,let batch=receipt.batch,entry.destination.hasPrefix(batch+"/") {
            return trash.appendingPathComponent(String(entry.destination.dropFirst(batch.count+1)))
        }
        let root = entry.kind == .moved ? (receipt.archive ?? receipt.roots[0]) : receipt.roots[0]
        return root.appendingPathComponent(entry.destination)
    }
}
