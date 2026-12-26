import XCTest
import PhotoMasterLocalization
@testable import PhotoMasterApp

final class OrganizationResultIndexTests:XCTestCase {
    func testCachedDuplicateCountUsesExtraCopiesAndExcludesSingletons() throws {
        let source=plan(3)
        let value=PhotoOrganizationPlan(roots:source.roots,rootIDs:source.rootIDs,files:source.files,
            groups:[.init(files:Array(source.files.prefix(3))),.init(files:[source.files[3]])])
        let index=try OrganizationResultIndex(plan:value)
        XCTAssertEqual(index.duplicateGroups.count,1)
        XCTAssertEqual(index.duplicateCount,2)
        XCTAssertEqual(index.duplicateCount,value.duplicateCount)
    }
    func testLiteralSearchPreservesNormalizedUnicodeAndRejectsEmbeddedNul() {
        let path="/사진/Caf\u{00e9}-日本-📸.JPG".decomposedStringWithCanonicalMapping.lowercased()
        for value in ["사진", "CAF\u{00c9}", "cafe\u{0301}", "cafe", "日本-📸", "📸.jpg", ""] {
            let query=value.decomposedStringWithCanonicalMapping.lowercased()
            XCTAssertEqual(OrganizationSearchNeedle(query).matches(path),path.contains(query),value)
        }
        XCTAssertFalse(OrganizationSearchNeedle("cafe\0ignored").matches(path))
        XCTAssertFalse(OrganizationSearchNeedle("不存在").matches(path))
        XCTAssertFalse(OrganizationSearchNeedle("👩").matches("👩‍💻"))
        XCTAssertTrue(OrganizationSearchNeedle("suffix").matches("prefix\0suffix"))
    }
    private func plan(_ count:Int) -> PhotoOrganizationPlan {
        let stamp=OrganizationFile.timespecValue(timespec(tv_sec:1,tv_nsec:0))
        var files: [OrganizationFile] = []
        for i in 0...count {
            let path = String(format: "한글-%03d.jpg", i)
            let digest = String(format: "%064x", i)
            let date = Date(timeIntervalSince1970: Double(i))
            let file = OrganizationFile(
                root: i == 0 ? 0 : 1, path: path, digest: digest, size: 1,
                device: 1, inode: UInt64(i + 1), modified: stamp, changed: stamp, date: date
            )
            files.append(file)
        }
        let groups = files.map { OrganizationGroup(files: [$0]) }
        let candidates = files.dropFirst().map {
            OrganizationCandidate(keeper: files[0], duplicate: $0, reason: "test")
        }
        let issues = files.dropFirst().map {
            OrganizationIssue(root: 1, path: $0.path, kind: .visualUnsupported, detail: "analysis unsupported")
        }
        return PhotoOrganizationPlan(
            roots: [URL(fileURLWithPath: "/fixture/O"), URL(fileURLWithPath: "/fixture/T")],
            rootIDs: [.init(device: 1, inode: 1), .init(device: 1, inode: 2)],
            files: files, groups: groups, candidates: candidates, issues: issues
        )
    }
    func testCandidateAndIssuePagesConstructOnlyVisibleRowsAndPreserveImportStatus() throws {
        for count in [0,49,50,51,101] {
            let plan=plan(count),actions=try plan.actions(keepers:[:],selectedGroups:[],selectedCandidates:[])
            let index=try OrganizationSearchIndex(plan:plan)
            for filter in [OrganizationReviewFilter.photos,.issues] {
                let recorder=OrganizationPerformanceRecorder(enabled:true)
                let page=OrganizationPerformance.$recorder.withValue(recorder) { OrganizationReviewProjection.page(plan:plan,review:.init(),actions:actions,category:.candidates,query:"",page:1,index:index,filter:filter) }
                XCTAssertEqual(page.total,count)
                XCTAssertLessThanOrEqual(page.entries.count,50)
                XCTAssertEqual(recorder.snapshot()["projection.rows"]?.items ?? 0,page.entries.count)
                if filter == .issues { XCTAssertTrue(page.entries.allSatisfy { $0.detail.contains(AppL10n.message("p1d2d94b99256")) }) }
                if count > 50 { XCTAssertTrue(page.entries[0].title.contains("051")) }
            }
        }
    }
    func testFullSearchFindsLastPageAndCanonicalKoreanPath() throws {
        let plan=plan(101),index=try OrganizationSearchIndex(plan:plan)
        let actions=try plan.actions(keepers:[:],selectedGroups:[],selectedCandidates:[])
        let query="/fixture/T/한글-101".precomposedStringWithCanonicalMapping
        let page=OrganizationReviewProjection.page(plan:plan,review:.init(),actions:actions,category:.candidates,query:query,page:99,index:index,filter:.issues)
        XCTAssertEqual(page.total,1); XCTAssertEqual(page.page,0)
        XCTAssertEqual(page.entries.map(\.title),["\(OrganizationInputLanguage.current[.comparison]) / 한글-101.jpg"])
    }
}
