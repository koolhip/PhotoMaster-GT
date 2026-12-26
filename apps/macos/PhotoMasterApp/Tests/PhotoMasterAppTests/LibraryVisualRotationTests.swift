import AppKit
import XCTest
@testable import PhotoMasterApp

final class LibraryVisualRotationTests: XCTestCase {
    private func image(quarterTurns: Int) throws -> (Data, Int, Int) {
        let width = 144, height = 96
        let source = try XCTUnwrap(CGContext(data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        for y in 0..<height {
            for x in 0..<width {
                source.setFillColor(red: CGFloat(x) / 144, green: CGFloat(y) / 96,
                    blue: CGFloat((x * 3 + y * 7) % 97) / 97, alpha: 1)
                source.fill(CGRect(x: x, y: y, width: 1, height: 1))
            }
        }
        let w = quarterTurns.isMultiple(of: 2) ? width : height
        let h = quarterTurns.isMultiple(of: 2) ? height : width
        let target = try XCTUnwrap(CGContext(data: nil, width: w, height: h,
            bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        target.translateBy(x: CGFloat(w) / 2, y: CGFloat(h) / 2)
        target.rotate(by: CGFloat(quarterTurns) * .pi / 2)
        target.draw(try XCTUnwrap(source.makeImage()), in: CGRect(x: -width / 2, y: -height / 2, width: width, height: height))
        let png = try XCTUnwrap(NSBitmapImageRep(cgImage: XCTUnwrap(target.makeImage())).representation(using: .png, properties: [:]))
        return (png, w, h)
    }

    func testQuarterTurnsRemainManualCandidatesInLibraryAndCrossComparison() throws {
        let original = try image(quarterTurns: 0)
        let feature = try XCTUnwrap(LibraryVisualSignature.make(original.0, width: original.1, height: original.2))
        let item = LibraryScanItem(id: "original", filename: "original.png", date: nil, mediaType: 1,
            resources: [.init(role: 1, digest: "original", bytes: 100)], visual: feature, issue: nil)
        let stamp = OrganizationFile.timespecValue(timespec(tv_sec: 1, tv_nsec: 0))
        let file = OrganizationFile(root: 0, path: "rotated.png", digest: "different", size: 101,
            device: 1, inode: 2, modified: stamp, changed: stamp, date: Date())
        let folder = PhotoOrganizationPlan(roots: [URL(fileURLWithPath: "/fixture")],
            rootIDs: [.init(device: 1, inode: 1)], files: [file], groups: [.init(files: [file])], candidates: [])
        for turn in 1...3 {
            let rotated = try image(quarterTurns: turn)
            let other = try XCTUnwrap(LibraryVisualSignature.make(rotated.0, width: rotated.1, height: rotated.2))
            XCTAssertTrue(feature.resembles(other), "quarter turns: \(turn)")
            let changed = LibraryScanItem(id: "rotated", filename: "rotated.png", date: nil, mediaType: 1,
                resources: [.init(role: 1, digest: "different", bytes: 101)], visual: other, issue: nil)
            let pair = try LibraryScanClassifier.report([item, changed], access: .full)
            XCTAssertEqual(pair.candidates.count, 1, "quarter turns: \(turn)")
            XCTAssertTrue(pair.groups.isEmpty)
            let library = try LibraryScanClassifier.report([item], access: .full)
            let cross = try LibraryFolderComparator.compare(library: library, folder: folder,
                visuals: [file.id: other], visualAnalyzed: true)
            XCTAssertEqual(cross.count(.similar), 1, "quarter turns: \(turn)")
            XCTAssertEqual(cross.count(.inLibrary), 0)
        }
    }
}
