import PhotoMasterLocalization
import Foundation

struct LibraryReviewProjection:Sendable {
    let entries:[PhotoReviewEntry]
    let total:Int
    let page:Int
    static func page(report:LibraryScanReport,category:PhotoReviewCategory,filter:OrganizationReviewFilter,query:String,page:Int) -> Self {
        OrganizationPerformance.measure("library.projection") {
            let count:Int
            switch category {
            case .duplicates:count=report.groups.count
            case .candidates:count=filter == .photos ? report.candidates.count : report.unresolved.count
            default:count=0
            }
            let window=OrganizationPageWindow.select(count:count,page:page,unfiltered:query.isEmpty) { i in
                if category == .duplicates { return report.groups[i].files.contains { $0.filename.localizedStandardContains(query) } }
                if filter == .photos { let pair=report.candidates[i]; return pair.first.filename.localizedStandardContains(query) || pair.second.filename.localizedStandardContains(query) }
                return report.unresolved[i].filename.localizedStandardContains(query)
            }
            let entries=window.positions.map { i -> PhotoReviewEntry in
                if category == .duplicates { let group=report.groups[i]; return .init(id:group.id,title:group.files.first?.filename ?? "",detail:AppL10n.text("p593c14a3a106", source: "동일 항목 \(group.files.count)개 · 사본 \(group.files.count-1)개")) }
                if filter == .photos { let pair=report.candidates[i]; return .init(id:pair.id,title:pair.second.filename,detail:AppL10n.text("p5bc3b4ba2692", source: "유사 후보 · 직접 비교 필요")) }
                let item=report.unresolved[i]; return .init(id:"issue:"+item.id,title:item.filename,detail:item.resources == nil ? AppL10n.text("p2ea7f3fc33b2", source: "원본 읽기 미완료") : AppL10n.text("pf9934ad852eb", source: "미리보기 분석 미완료"))
            }
            OrganizationPerformance.recorder.record("library.projection.rows",items:entries.count)
            return .init(entries:entries,total:window.total,page:window.page)
        }
    }
}
