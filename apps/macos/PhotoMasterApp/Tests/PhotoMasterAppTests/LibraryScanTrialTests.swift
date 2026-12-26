import AppKit
import CryptoKit
import Darwin
import XCTest
@testable import PhotoMasterApp

/// Classifier proof only: never imports synthetic images into Photos.
final class LibraryScanTrialTests: XCTestCase {
    func testTwoHundredThousandSyntheticRecords() throws {
        guard ProcessInfo.processInfo.environment["PM_LIBRARY_SCAN_SCALE"] == "1" else {
            throw XCTSkip("Opt-in 200k classifier metadata trial; no original photo reads.")
        }
        let count = 200_000
        var records: [LibraryScanItem] = []
        records.reserveCapacity(count)
        for index in 0..<count {
            records.append(.init(id: "asset-\(index)", filename: "photo-\(index).jpg",
                date: Date(timeIntervalSince1970: index.isMultiple(of: 2) ? 20 : 10), mediaType: 1,
                resources: [.init(role: 1, digest: "fixture-\(index / 2)", bytes: 512)], visual: nil, issue: nil))
        }
        let started = ProcessInfo.processInfo.systemUptime
        let report = try LibraryScanClassifier.report(records, access: .full)
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        XCTAssertEqual(report.inspected, count)
        XCTAssertEqual(report.groups.count, count / 2)
        XCTAssertEqual(report.duplicateCount, count / 2)
        XCTAssertTrue(report.candidates.isEmpty)
        XCTAssertTrue(report.unresolved.isEmpty)
        XCTAssertTrue(report.groups.allSatisfy { $0.files.count == 2 && $0.files.first?.date == Date(timeIntervalSince1970: 10) })
        var usage = rusage(); _ = getrusage(RUSAGE_SELF, &usage)
        print("LIBRARY_CLASSIFIER_200K records=\(count) groups=\(report.groups.count) seconds=\(elapsed) processPeakRSSBytes=\(usage.ru_maxrss) originalBytesRead=0")
    }

    func testFiftySyntheticImageResourceContentsAndVisualCoverage() throws {
        guard let path = ProcessInfo.processInfo.environment["PM_ORGANIZER_50_TRIAL"] else {
            throw XCTSkip("Opt-in existing pristine synthetic 50-image fixture.")
        }
        struct Truth: Decodable {
            struct File: Decodable { let root: String; let path: String; let lineage: Int; let kind: String; let sha256: String }
            let files: [File]
        }
        let base = URL(fileURLWithPath: path)
        let truth = try JSONDecoder().decode(Truth.self, from: Data(contentsOf: base.appendingPathComponent("truth.json")))
        XCTAssertEqual(truth.files.count, 50)
        let records = try truth.files.map { file in
            try autoreleasepool {
                let data = try Data(contentsOf: base.appendingPathComponent(file.root).appendingPathComponent(file.path))
                let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                XCTAssertEqual(digest, file.sha256)
                let image = try XCTUnwrap(NSImage(data: data)?.cgImage(forProposedRect: nil, context: nil, hints: nil))
                return LibraryScanItem(id: file.root + "/" + file.path, filename: file.path,
                    date: Date(timeIntervalSince1970: file.kind.contains("exact-copy") ? 20 : 10), mediaType: 1,
                    resources: [.init(role: 1, digest: digest, bytes: UInt64(data.count))],
                    visual: LibraryVisualSignature.make(data, width: image.width, height: image.height), issue: nil)
            }
        }
        let report = try LibraryScanClassifier.report(records, access: .full)
        XCTAssertEqual(report.inspected, 50)
        XCTAssertEqual(report.groups.count, 12)
        XCTAssertEqual(report.duplicateCount, 12)
        let byID = Dictionary(uniqueKeysWithValues: truth.files.map { ($0.root + "/" + $0.path, $0) })
        XCTAssertTrue(report.groups.allSatisfy { !byID[$0.files[0].id]!.kind.contains("exact-copy") })
        let variants = truth.files.filter { $0.kind == "rotated-resized-recompressed" }
        let found = variants.filter { variant in
            let id = variant.root + "/" + variant.path
            return report.candidates.contains { pair in
                let other = pair.first.id == id ? pair.second.id : pair.second.id == id ? pair.first.id : ""
                return byID[other]?.lineage == variant.lineage
            }
        }
        XCTAssertEqual(found.count, variants.count, "All known rotated/resized/recompressed variants must remain manual candidates")
        print("LIBRARY_CLASSIFIER_50 images=50 exactExtraCopies=\(report.duplicateCount) candidatePairs=\(report.candidates.count) knownVariantsFound=\(found.count)/\(variants.count) missing=\(variants.filter { variant in !found.contains { $0.path == variant.path } }.map(\.path))")
    }
}
