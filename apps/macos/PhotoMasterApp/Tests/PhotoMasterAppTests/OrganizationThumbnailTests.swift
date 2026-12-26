import CoreGraphics
import ImageIO
import XCTest
@testable import PhotoMasterApp

final class OrganizationThumbnailTests:XCTestCase {
    func testCurrentPageThumbnailsFollowReviewedKeeperWithoutMaterializingOtherPages() throws {
        let base=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:base) }
        let o=base.appendingPathComponent("O"),t=base.appendingPathComponent("T")
        for root in [o,t] { try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true) }
        for i in 0..<55 {
            for root in [o,t] { try Data([UInt8(i)]).write(to:root.appendingPathComponent(String(format:"%02d.png",i))) }
        }
        let plan=try PhotoFolderOrganizer.scan(roots:[o,t]),group=try XCTUnwrap(plan.groups.first)
        let chosen=try XCTUnwrap(group.files.first{$0.root == 1})
        var review=OrganizationReviewState(); review.keepers[group.id]=chosen.id
        let page=OrganizationReviewProjection.page(plan:plan,review:review,actions:nil,category:.duplicates,query:"",page:0)
        XCTAssertEqual(page.entries.count,50)
        XCTAssertEqual(page.entries.first{$0.id == group.id}?.previewFile?.id,chosen.id)
        XCTAssertEqual(OrganizationReviewProjection.page(plan:plan,review:review,actions:nil,category:.duplicates,query:"",page:1).entries.count,5)
    }
    func testExactPairPinsKeeperAcrossCopyPagesAndRejectsStaleSelection() throws {
        let base=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:base) }
        try FileManager.default.createDirectory(at:base,withIntermediateDirectories:true)
        for i in 0..<52 { try Data([1]).write(to:base.appendingPathComponent(String(format:"%02d.png",i))) }
        let plan=try PhotoFolderOrganizer.scan(roots:[base]),group=try XCTUnwrap(plan.duplicateGroups.first)
        let keeper=group.files[0]
        let pair=OrganizationThumbnailSelection.pair(in:group,keeperID:keeper.id,page:1)
        XCTAssertEqual(pair.map(\.id),[keeper.id,group.files[50].id])
        let switched=OrganizationThumbnailSelection.pair(in:group,keeperID:group.files[51].id,page:1)
        XCTAssertEqual(switched.map(\.id),[group.files[51].id,group.files[50].id])
        XCTAssertEqual(OrganizationThumbnailSelection.pair(in:group,keeperID:"stale",page:0).first?.id,group.keeper.id)
        let filtered=[group.files[51]]
        XCTAssertEqual(OrganizationThumbnailSelection.pair(in:group,keeperID:keeper.id,page:0,matching:filtered).map(\.id),[keeper.id,group.files[51].id])
    }
    func testPreviewMetadataParsesEmbeddedPNGDescriptionAndRejectsPlainPNG() throws {
        func makePNG(description: String?) throws -> Data {
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            guard let ctx = CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 16,
                                      space: colorSpace, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
                  let cgImage = ctx.makeImage() else { throw XCTSkip("CGContext unavailable") }
            let out = NSMutableData()
            let dest = try XCTUnwrap(CGImageDestinationCreateWithData(out, "public.png" as CFString, 1, nil))
            let props: [CFString: Any]? = description.map {
                [kCGImagePropertyPNGDictionary: [kCGImagePropertyPNGDescription: $0]]
            }
            CGImageDestinationAddImage(dest, cgImage, props as CFDictionary?)
            XCTAssertTrue(CGImageDestinationFinalize(dest))
            return out as Data
        }

        let plain = try makePNG(description: nil)
        XCTAssertNil(ComparisonPreviewMetadata.parse(fromPNG: plain))

        let tagged = try makePNG(description: #"PMMETA:{"bits":10,"depth":true,"fmt":"HEIC","h":3024,"hdr":true,"w":4032}"#)
        let parsed = try XCTUnwrap(ComparisonPreviewMetadata.parse(fromPNG: tagged))
        XCTAssertEqual(parsed, ComparisonPreviewMetadata(width: 4032, height: 3024, format: "HEIC", hasHDR: true, hasDepth: true, bitDepth: 10))
        XCTAssertEqual(parsed.resolutionLabel, "4032×3024")
        let detail = try XCTUnwrap(DecodedPreview(png:tagged,compact:false))
        let row = try XCTUnwrap(DecodedPreview(png:tagged,compact:true))
        XCTAssertEqual(detail.metadata,parsed)
        XCTAssertNil(row.metadata)
        XCTAssertEqual(row.image.width,detail.image.width)
        XCTAssertNil(DecodedPreview(png:Data(),compact:true))
    }
}
