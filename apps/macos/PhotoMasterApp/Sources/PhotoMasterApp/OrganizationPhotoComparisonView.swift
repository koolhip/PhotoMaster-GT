import PhotoMasterLocalization
import SwiftUI
import AppKit

/// Measures once, so hidden alternate layouts never start extra preview requests.
struct PhotoPairLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width=max(0,proposal.width ?? 600), stacked=width < 600
        let cell=stacked ? width : max(0,(width-16)/2)
        let heights=subviews.map { $0.sizeThatFits(.init(width:cell,height:nil)).height }
        return .init(width:width,height:stacked ? heights.reduce(0,+)+CGFloat(max(0,heights.count-1))*16 : heights.max() ?? 0)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let stacked=bounds.width < 600, cell=stacked ? bounds.width : max(0,(bounds.width-16)/2)
        var y=bounds.minY
        for (index,view) in subviews.enumerated() {
            view.place(at:.init(x:stacked ? bounds.minX : bounds.minX+CGFloat(index)*(cell+16),y:y),anchor:.topLeading,proposal:.init(width:cell,height:nil))
            if stacked { y += view.sizeThatFits(.init(width:cell,height:nil)).height+16 }
        }
    }
}

struct OrganizationPhotoComparisonView: View {
    @ObservedObject var controller: OrganizationSessionController
    let plan: PhotoOrganizationPlan
    let pair: OrganizationCandidate
    let disposition: DuplicateDisposition
    var onRelatedCandidate: (String) -> Void = { _ in }
    @State private var ready: Set<String> = []
    @State private var metadataByFile: [String: ComparisonPreviewMetadata] = [:]
    private var keeper: String { controller.review.candidateKeepers[pair.id] ?? pair.keeper.id }
    private var approved: Bool { controller.review.selectedCandidates.contains(pair.id) }
    private var first: OrganizationFile { plan.comparisonFile(pair.keeper,review:controller.review,index:controller.searchIndex) }
    private var second: OrganizationFile { plan.comparisonFile(pair.duplicate,review:controller.review,index:controller.searchIndex) }
    private var previewsReady: Bool { ready.contains(first.id) && ready.contains(second.id) }
    private var otherMoves: Bool { !approved && (controller.actionsSnapshot?.duplicateIDs.contains(first.id) == true || controller.actionsSnapshot?.duplicateIDs.contains(second.id) == true) }

    var body: some View {
        VStack(alignment:.leading,spacing:16) {
            HStack {
                Text(AppL10n.text("p0e570753f6f8", source: "사진 비교")).font(.title3.bold())
                Spacer()
                Picker(AppL10n.text("p17ae12e2df55", source: "이 비교의 보관 방법"),selection:Binding(get:{approved},set:{ update(keeper:keeper,approved:$0) })) {
                    Text(AppL10n.text("pa9b7b0299108", source: "둘 다 보관")).tag(false)
                    Text(AppL10n.text("p14288e704eaa", source: "선택한 사진만 보관")).tag(true).disabled(!previewsReady && !approved)
                }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: 340).accessibilityIdentifier("comparison-disposition")
            }
            Text(AppL10n.text("p1fae5405dbe7", source: "비슷한 사진입니다. 사진을 확인하고 보관 방법을 선택하세요.")).font(.caption).foregroundStyle(.secondary)
            PhotoPairLayout {
                photo(first,choice:pair.keeper.id)
                photo(second,choice:pair.duplicate.id)
            }
            if otherMoves {
                Text(AppL10n.text("p347ea41f375f", source: "다른 비교의 선택으로 이 사진 중 일부가 이동 예정입니다. 여기서 ‘둘 다 보관’을 선택해도 다른 비교의 선택은 해제되지 않습니다.")).font(.callout)
                Menu(AppL10n.text("p8db01001efba", source: "관련 선택 확인")) {
                    ForEach(plan.candidates.filter { $0.id != pair.id && controller.review.selectedCandidates.contains($0.id) &&
                        [$0.keeper.digest,$0.duplicate.digest].contains(where:{ $0 == pair.keeper.digest || $0 == pair.duplicate.digest }) }) { related in
                        Button(related.keeper.displayLabel+" ↔ "+related.duplicate.displayLabel) { onRelatedCandidate(related.id) }
                    }
                }
            }
            if !previewsReady { Text(approved ? AppL10n.text("p8dbedf5952dc", source: "미리보기를 확인할 수 없습니다. 저장된 선택은 유지됩니다. 둘 다 보관으로 바꿀 수 있습니다.") : AppL10n.text("pa0d6fd836056", source: "두 사진의 미리보기를 확인한 뒤 사본 처리를 선택할 수 있습니다.")).font(.caption).foregroundStyle(.secondary) }
            Text(outcome).font(.callout).textSelection(.enabled).accessibilityIdentifier("comparison-outcome")
            Text(AppL10n.text("p3e6a7f4d85b8", source: "실제 복사·이동은 정리하기를 누른 뒤 실행합니다.")).font(.caption).foregroundStyle(.secondary)
        }
    }
    private func update(keeper: String, approved: Bool) {
        controller.updateCandidate(pair.id,keeper:keeper,treatAsCopy:approved,previewsReady:previewsReady)
    }
    private func photo(_ file: OrganizationFile, choice: String) -> some View {
        let chosen=keeper == choice
        let moves=controller.actionsSnapshot?.duplicateIDs.contains(file.id) == true
        return VStack(alignment:.leading,spacing:8) {
            HStack {
                Text("\(file.root == 0 ? OrganizationInputLanguage.current[.reference] : OrganizationInputLanguage.current[.comparison]) · \(plan.roots[file.root].lastPathComponent)").font(.caption).lineLimit(1).truncationMode(.middle)
                Spacer()
                if !controller.actionsPending, moves { WorkspaceBadge(AppL10n.message("p3efcc306a767"), symbol: "folder.badge.plus", warning: true) }
                else if chosen { WorkspaceBadge(AppL10n.message("p5cef72db72ce"), symbol: "checkmark.circle.fill") }
            }
            ComparisonPreview(root:plan.roots[file.root],relative:file.path,height:224,request:controller.previewRequest(file,plan:plan),onReady:{ loaded in
                if loaded { ready.insert(file.id) } else { ready.remove(file.id) }
            },onMetadata:{ meta in
                if let meta { metadataByFile[file.id] = meta } else { metadataByFile.removeValue(forKey: file.id) }
            })
                .id(file.id+":"+file.digest)
                .padding(3)
                .clipShape(RoundedRectangle(cornerRadius: 7))
            Button { update(keeper:choice,approved:approved) } label: {
                Label(AppL10n.text("p1cee3ebab966", source: "이 사진 남기기"),systemImage:chosen ? "largecircle.fill.circle" : "circle")
            }.buttonStyle(.plain).padding(.vertical,6)
                .disabled(approved && !previewsReady && !chosen)
                .accessibilityLabel(AppL10n.text("pe1b78e553404", source: "\(file.displayLabel) 이 사진 남기기"))
                .accessibilityValue(chosen ? AppL10n.text("p3622ad893c69", source: "선택됨") : AppL10n.text("p1ce617acc8c4", source: "선택 안 됨"))
                .accessibilityIdentifier(choice == pair.keeper.id ? "comparison-keep-first" : "comparison-keep-second")
            Text(URL(fileURLWithPath:file.path).lastPathComponent).font(.system(size:12)).lineLimit(1).truncationMode(.middle).help(file.path).textSelection(.enabled)
            PhotoMetadataBadges(metadata: metadataByFile[file.id], fileSize: file.size)
            DisclosureGroup(AppL10n.text("pd6a8c525cd47", source: "상세 정보")) {
                VStack(alignment:.leading,spacing:6) {
                    Text(plan.roots[file.root].appendingPathComponent(file.path).path).textSelection(.enabled)
                    Text(AppL10n.text("pe65ca89dabda", source: "생성일 \(AppL10n.date(file.date))"))
                    Text(AppL10n.text("p9d6a6ddb73d8", source: "생성일은 촬영일이나 원본 품질을 의미하지 않습니다."))
                    Button(AppL10n.text("pe5c681fe2c4a", source: "Finder에서 보기")) { NSWorkspace.shared.activateFileViewerSelecting([plan.roots[file.root].appendingPathComponent(file.path)]) }
                }.font(.caption).foregroundStyle(.secondary)
            }.font(.caption)
        }.workspaceCard(selected: chosen, padding: 12)
    }
    private var outcome: String {
        if controller.actionsPending { return AppL10n.text("p1553b7a9bb84", source: "선택을 반영하고 있습니다…") }
        if let error=controller.actionError { return error }
        guard let actions=controller.actionsSnapshot else { return AppL10n.text("pd6ac7455b831", source: "처리 계획을 확인하고 있습니다…") }
        let destination=disposition == .trash ? AppL10n.text("pe4c9ff36de6c", source: "휴지통") : AppL10n.text("p591bc88ca27b", source: "중복 사진 폴더")
        // Resolve through exact groups: the visual representative may not be the user's exact keeper.
        return [pair.keeper,pair.duplicate].map { file in
            let actual=plan.comparisonFile(file,review:controller.review,index:controller.searchIndex)
            if actions.duplicateIDs.contains(actual.id) { return AppL10n.text("p11f264c69eda", source: "\(actual.displayLabel) → \(destination)로 이동") }
            return AppL10n.text("pa63869bd8e87", source: "\(actual.displayLabel) → 현재 위치에 보관")
        }.joined(separator:"\n")
    }
}
