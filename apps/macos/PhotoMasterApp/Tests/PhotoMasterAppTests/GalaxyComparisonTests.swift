import CryptoKit
import Foundation
import XCTest
import ImageIO
import CoreGraphics
@testable import PhotoMasterApp

final class GalaxyComparisonTests: XCTestCase {
    private final class Phone: GalaxyReading {
        var folders: [UInt32:[GalaxyItem]] = [:]
        var bytes: [UInt32:Data] = [:]
        var reads: [UInt32] = []
        var changed = false
        var prefixes: [UInt32: Data] = [:]
        var prefixReads: [UInt32] = []
        var fullReads: [UInt32] = []
        func imagePrefix(_ item: GalaxyItem, storage: UInt32) throws -> Data? {
            prefixReads.append(item.id)
            return prefixes[item.id]
        }
        func children(_ folder: GalaxyFolder) throws -> [GalaxyItem] {
            guard let items = folders[folder.handle] else { throw GalaxyFailure.changed }
            return items
        }
        func digest(_ item: GalaxyItem, storage: UInt32) throws -> String? {
            reads.append(item.id)
            guard let data = bytes[item.id] else { return nil }
            return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
        func read(_ item: GalaxyItem, storage: UInt32, into output: FileHandle) throws -> Bool {
            fullReads.append(item.id)
            guard let data = bytes[item.id] else { return false }
            try output.write(contentsOf: data)
            return true
        }
        func verify(_ folder: GalaxyFolder, handles: Set<UInt32>) throws {
            guard !changed, try Set(children(folder).map(\.id)) == handles else { throw GalaxyFailure.changed }
        }
        func add(_ id: UInt32, _ parent: UInt32, _ name: String, _ data: Data) {
            folders[parent, default: []].append(.init(id: id, name: name, folder: false, size: Int64(data.count)))
            bytes[id] = data
        }
    }
    private let dcim = GalaxyFolder(storage: 1, handles: [1], path: "Phone/DCIM")
    private let pictures = GalaxyFolder(storage: 1, handles: [2], path: "Phone/Pictures")
    private func fixture() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return url
    }

    func testMultipleTargetsNestedRenamedDuplicatesAndChangedBytes() throws {
        let root = try fixture()
        let phone = Phone()
        let originals = ["A.jpg":"abc", "B.jpg":"abc", "C.jpg":"def", "D.jpg":"ghi", "E.jpg":"jkl"]
        for (name, text) in originals { try Data(text.utf8).write(to: root.appendingPathComponent(name)) }
        phone.folders[1] = [.init(id: 3, name: "카메라", folder: true, size: 0)]
        phone.add(4, 3, "B.jpg", Data("abc".utf8))
        phone.add(5, 2, "다른 이름.jpg", Data("def".utf8))
        phone.add(6, 2, "D.jpg", Data("ghX".utf8))
        phone.add(7, 2, "other.png", Data("other".utf8))
        let before = phone.bytes
        let result = try GalaxyComparison.run(origin: root, targets: [dcim, pictures], reader: phone)
        XCTAssertEqual(result.matched.map(\.source), ["B.jpg", "C.jpg"])
        XCTAssertEqual(result.matched.map(\.destination), ["Phone/DCIM/카메라/B.jpg","Phone/Pictures/다른 이름.jpg"])
        // Three-byte mock JPEGs cannot be decoded. Exact byte matches remain
        // valid, but a failed visual comparison cannot establish absence.
        XCTAssertTrue(result.missing.isEmpty)
        XCTAssertEqual(result.uncertain.map(\.source), ["A.jpg","D.jpg","E.jpg"])
        XCTAssertEqual(Set(phone.reads), [4,5,6])
        XCTAssertEqual(before, phone.bytes)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted(), originals.keys.sorted())
        for (name, text) in originals { XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(name)), Data(text.utf8)) }
    }

    func testUnreadableAndLinkNeverReportedAsMissing() throws {
        let root = try fixture()
        let phone = Phone()
        try Data("abc".utf8).write(to: root.appendingPathComponent("a"))
        try Data("defg".utf8).write(to: root.appendingPathComponent("b"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: root.appendingPathComponent("a"))
        phone.add(10, 1, "x", Data("abc".utf8))
        phone.bytes.removeAll()
        let result = try GalaxyComparison.run(origin: root, targets: [dcim], reader: phone)
        XCTAssertEqual(Set(result.uncertain.map(\.source)), ["a", "link"])
        XCTAssertEqual(result.missing.map(\.source), ["b"])
        XCTAssertEqual(result.unreadable, ["Phone/DCIM/x"])
    }

    func testInvalidSelectionDisconnectAndChangingListingAbort() throws {
        let root = try fixture()
        try Data("abc".utf8).write(to: root.appendingPathComponent("a"))
        let phone = Phone()
        let child = GalaxyFolder(storage: 1, handles: [1,3], path: "Phone/DCIM/x")
        for selected in [[dcim, child], [child, dcim], [dcim, dcim]] {
            XCTAssertThrowsError(try GalaxyComparison.run(origin: root, targets: selected, reader: phone)) {
                XCTAssertEqual($0 as? GalaxyFailure, .overlap)
            }
        }
        XCTAssertThrowsError(try GalaxyComparison.run(origin: root, targets: [], reader: phone))
        XCTAssertThrowsError(try GalaxyComparison.run(origin: root, targets: [dcim], reader: phone))
        phone.folders[1] = []
        phone.changed = true
        XCTAssertThrowsError(try GalaxyComparison.run(origin: root, targets: [dcim], reader: phone))
        phone.changed = false
        phone.add(10,1,"a",Data("abc".utf8))
        phone.folders[2] = phone.folders[1]
        XCTAssertThrowsError(try GalaxyComparison.run(origin: root, targets: [dcim,pictures], reader: phone))
    }

    func testReaderProcessUsesNumericReadRequestsAndRejectsTruncation() throws {
        let root = try fixture()
        let helper = root.appendingPathComponent("reader")
        let script = #"""
        #!/bin/sh
        echo '{"kind":"phone","name":"S10"}'
        echo '{"kind":"storage","id":1,"name":"Phone"}'
        echo '{"kind":"end"}'
        while read -r command; do
          case "$command" in
            "L 1 4294967295") echo '{"kind":"folder","id":1,"name":"Camera","size":0}'; echo '{"kind":"end"}' ;;
            "L 1 1") echo '{"kind":"file","id":7,"name":"a; b.jpg","size":3}'; echo '{"kind":"end"}' ;;
            "H 1 7") echo '{"kind":"progress"}'; echo '{"kind":"digest","size":3,"digest":"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"}' ;;
            "V 1 1") echo '{"kind":"handle","id":7}'; echo '{"kind":"end"}' ;;
            *) exit 3 ;;
          esac
        done
        """#
        try Data(script.utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let reader = try GalaxyReader(executable: helper)
        let (name, roots) = try reader.connect()
        XCTAssertEqual(name, "S10")
        let store = try XCTUnwrap(roots.first)
        let camera = store.child(try XCTUnwrap(reader.children(store).first))
        let file = try XCTUnwrap(reader.children(camera).first)
        XCTAssertEqual(try reader.digest(file, storage: 1), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        try reader.verify(camera, handles: [7])
        XCTAssertThrowsError(try reader.digest(.init(id: 7, name: file.name, folder: false, size: 4), storage: 1))
        XCTAssertThrowsError(try reader.children(pictures))
    }

    func testVerificationDiagnosticsAreOptInAndContainOnlyCountsAndReason() throws {
        let helper = try fixture().appendingPathComponent("verification-reader")
        let script = #"""
        #!/bin/sh
        while read -r command; do
          case "$command" in
            "V 1 901") echo '{"kind":"handle","id":702}'; echo '{"kind":"handle","id":701}' ;;
            "V 1 902") echo '{"kind":"handle","id":703}' ;;
            "V 1 903") echo '{"kind":"handle","id":701}'; echo '{"kind":"handle","id":701}' ;;
            "V 1 904") echo '{"kind":"handle","id":701}' ;;
            "V 1 905") echo '{"kind":"failed","name":"private.jpg","id":703}' ;;
            *) exit 3 ;;
          esac
          echo '{"kind":"end"}'
        done
        """#
        try Data(script.utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let cases: [(UInt32, String?, String)] = [
            (902, "1", "received=1 remaining=2 reason=added"),
            (903, "1", "received=2 remaining=1 reason=duplicate"),
            (904, "1", "received=1 remaining=1 reason=missing"),
            (905, "1", "received=0 remaining=2 reason=response_failure"),
            (905, nil, ""), (905, "true", "")
        ]
        for (handle, flag, expected) in cases {
            let output = Pipe()
            let environment = flag.map { ["PM_GALAXY_QA_DIAGNOSTICS": $0] } ?? [:]
            let reader = try GalaxyReader(executable: helper, environment: environment,
                                          standardError: output.fileHandleForWriting)
            // A different order must succeed silently before an actual mismatch.
            try reader.verify(.init(storage: 1, handles: [901], path: "private"), handles: [701,702])
            XCTAssertThrowsError(try reader.verify(.init(storage: 1, handles: [handle], path: "private"),
                                                   handles: [701,702])) {
                XCTAssertEqual($0 as? GalaxyFailure, .changed)
            }
            try output.fileHandleForWriting.close()
            let log = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            XCTAssertEqual(log, expected.isEmpty ? "" : "galaxy stage=verify folders_verified=1 expected=2 \(expected)\n")
        }
    }

    @MainActor
    func testCancelDuringIdleReadReturnsWithoutFinalizing() async throws {
        let helper = try fixture().appendingPathComponent("waiting-reader")
        try Data("#!/bin/sh\nread -r request\n".utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let session = GalaxySession(executable: helper)
        let task = Task { try await session.connect() }
        try await Task.sleep(for: .milliseconds(150))
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancelled connection must not publish a device")
        } catch is CancellationError {}
    }

    private func jpeg(_ pattern: Int, quality: Double = 0.96, time: String? = nil) throws -> Data {
        let width = 384
        var pixels = [UInt8]()
        for y in 0..<width {
            for x in 0..<width {
                let bright = pattern == 0 ? x / 40 % 2 == 0 : y / 40 % 2 == 0
                pixels.append(UInt8((bright ? 155 : 35) + (x + 2*y) % 50))
            }
        }
        let provider = try XCTUnwrap(CGDataProvider(data: Data(pixels) as CFData))
        let image = try XCTUnwrap(CGImage(width: width, height: width, bitsPerComponent: 8,
            bitsPerPixel: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: [], provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let data = NSMutableData()
        let sink = try XCTUnwrap(CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil))
        var properties: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        if let time { properties[kCGImagePropertyExifDictionary] = [kCGImagePropertyExifDateTimeOriginal: time] }
        CGImageDestinationAddImage(sink, image, properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(sink))
        return data as Data
    }

    func testCompressedRenamedPhotoAndRealOmissionWithMisleadingName() throws {
        let root = try fixture()
        let phone = Phone()
        try jpeg(0).write(to: root.appendingPathComponent("renamed.jpg"))
        try jpeg(1).write(to: root.appendingPathComponent("absent.jpg"))
        phone.add(17, 1, "absent.jpg", try jpeg(0, quality: 0.67))
        let result = try GalaxyComparison.run(origin: root, targets: [dcim], reader: phone)
        XCTAssertTrue(result.matched.isEmpty)
        XCTAssertEqual(result.converted.map(\.source), ["renamed.jpg"])
        XCTAssertEqual(result.converted.map(\.destination), ["Phone/DCIM/absent.jpg"])
        XCTAssertEqual(result.missing.map(\.source), ["absent.jpg"])
        XCTAssertTrue(result.uncertain.isEmpty)
    }

    func testSameNameDifferentPhotoAndCompressedCopyWithUnrelatedName() throws {
        let root = try fixture()
        let phone = Phone()
        try jpeg(0).write(to: root.appendingPathComponent("A.jpg"))
        phone.add(10, 1, "A.jpg", try jpeg(1))
        phone.add(11, 2, "other.jpeg", try jpeg(0, quality: 0.8))
        let result = try GalaxyComparison.run(origin: root, targets: [dcim, pictures], reader: phone)
        XCTAssertEqual(result.converted.map(\.destination), ["Phone/Pictures/other.jpeg"])
        XCTAssertTrue(result.missing.isEmpty)
    }

    func testConvertedCopyCannotSatisfyTwoReferences() throws {
        let root = try fixture()
        let phone = Phone()
        try jpeg(0).write(to: root.appendingPathComponent("first.jpg"))
        try jpeg(0, quality: 0.91).write(to: root.appendingPathComponent("second.jpg"))
        phone.add(10, 1, "second.jpg", try jpeg(0, quality: 0.7))
        let result = try GalaxyComparison.run(origin: root, targets: [dcim], reader: phone)
        XCTAssertEqual(result.converted.map(\.source), ["second.jpg"])
        XCTAssertEqual(result.uncertain.map(\.source), ["first.jpg"])
        XCTAssertTrue(result.missing.isEmpty)
    }

    func testCollisionRetriesRenamedPhotoAcrossFoldersBeforePending() throws {
        let root = try fixture()
        try jpeg(0).write(to: root.appendingPathComponent("render.jpeg"))
        try jpeg(0, quality: 0.91).write(to: root.appendingPathComponent("original.jpg"))
        let phone = Phone()
        phone.add(10, 1, "original.jpg", try jpeg(0, quality: 0.7))
        phone.add(11, 2, "renamed.jpeg", try jpeg(0, quality: 0.72))
        phone.add(12, 2, ".pending-01.jpeg", try jpeg(0))
        for targets in [[dcim, pictures], [pictures, dcim]] {
            let result = try GalaxyComparison.run(origin: root, targets: targets, reader: phone)
            let pairs = Dictionary(uniqueKeysWithValues: result.converted.map { ($0.source, $0.destination ?? "") })
            XCTAssertEqual(pairs, ["original.jpg":"Phone/DCIM/original.jpg", "render.jpeg":"Phone/Pictures/renamed.jpeg"])
            XCTAssertTrue(result.pending.isEmpty && result.uncertain.isEmpty && result.missing.isEmpty && result.matched.isEmpty)
        }
    }

    func testCollisionFindsConvertedPendingCandidateDespiteUnrelatedNamesake() throws {
        let root = try fixture()
        try jpeg(0).write(to: root.appendingPathComponent("render.jpeg"))
        try jpeg(0, quality: 0.91).write(to: root.appendingPathComponent("original.jpg"))
        let phone = Phone()
        phone.add(10, 1, "original.jpg", try jpeg(0, quality: 0.7))
        phone.add(11, 1, "render.jpeg", try jpeg(1))
        phone.add(12, 2, ".pending-123-AB_pending_demo.jpeg", try jpeg(0, quality: 0.85))
        let result = try GalaxyComparison.run(origin: root, targets: [dcim, pictures], reader: phone)
        XCTAssertEqual(result.converted.map(\.source), ["original.jpg"])
        XCTAssertEqual(result.pending.map(\.source), ["render.jpeg"])
        XCTAssertEqual(result.pending.map(\.destination), ["Phone/Pictures/.pending-123-AB_pending_demo.jpeg"])
        XCTAssertTrue(result.matched.isEmpty && result.uncertain.isEmpty && result.missing.isEmpty)
    }

    func testPendingDigestIsTemporaryEvenWithoutExtensionAndNeverReused() throws {
        let root = try fixture()
        let bytes = Data("identical".utf8)
        for name in ["a","b"] { try bytes.write(to: root.appendingPathComponent(name)) }
        let phone = Phone()
        phone.add(7, 1, ".PENDING", bytes)
        let result = try GalaxyComparison.run(origin: root, targets: [dcim], reader: phone)
        XCTAssertEqual(result.pending.map(\.destination), ["Phone/DCIM/.PENDING"])
        XCTAssertEqual(result.uncertain.count, 1)
        XCTAssertEqual(Set((result.pending + result.uncertain).map(\.source)), ["a", "b"])
        XCTAssertTrue(result.matched.isEmpty && result.converted.isEmpty && result.missing.isEmpty)
    }

    func testOrdinaryExactBeatsPendingRegardlessOfOrderAndName() throws {
        let root = try fixture()
        let data = try jpeg(0)
        try data.write(to: root.appendingPathComponent("photo.jpg"))
        let phone = Phone()
        phone.add(7, 1, ".Pending-999-photo.jpg", data)
        phone.add(8, 2, "not.pending-photo.jpg", data)
        for targets in [[dcim, pictures], [pictures, dcim]] {
            let result = try GalaxyComparison.run(origin: root, targets: targets, reader: phone)
            XCTAssertEqual(result.matched.map(\.destination), ["Phone/Pictures/not.pending-photo.jpg"])
            XCTAssertTrue(result.pending.isEmpty)
        }
    }

    func testOneTemporaryConversionCannotSatisfyTwoSources() throws {
        let root = try fixture()
        try jpeg(0).write(to: root.appendingPathComponent("first.jpg"))
        try jpeg(0, quality: 0.91).write(to: root.appendingPathComponent("second.jpg"))
        let phone = Phone()
        phone.add(12, 1, ".pending-123.jpeg", try jpeg(0, quality: 0.72))
        let result = try GalaxyComparison.run(origin: root, targets: [dcim], reader: phone)
        XCTAssertEqual(result.pending.count, 1)
        XCTAssertEqual(result.uncertain.count, 1)
        XCTAssertTrue(result.matched.isEmpty && result.converted.isEmpty && result.missing.isEmpty)
    }

    func testUnrelatedPendingIsNotEvidenceAndFailedReadCannotProveLoss() throws {
        let root = try fixture()
        try jpeg(0).write(to: root.appendingPathComponent("photo.jpg"))
        let phone = Phone()
        phone.add(12, 1, ".pending-123.jpeg", try jpeg(1, quality: 0.72))
        let absent = try GalaxyComparison.run(origin: root, targets: [dcim], reader: phone)
        XCTAssertEqual(absent.missing.map(\.source), ["photo.jpg"])
        XCTAssertTrue(absent.pending.isEmpty)
        phone.bytes.removeAll()
        let failed = try GalaxyComparison.run(origin: root, targets: [dcim], reader: phone)
        XCTAssertTrue(failed.missing.isEmpty && failed.pending.isEmpty)
        XCTAssertEqual(failed.uncertain.map(\.source), ["photo.jpg"])
        XCTAssertEqual(failed.unreadable, ["Phone/DCIM/.pending-123.jpeg"])
    }

    private func collision(_ time: String?) throws -> (URL, Phone) {
        let root = try fixture()
        try jpeg(0, time: time).write(to: root.appendingPathComponent("render.jpeg"))
        try jpeg(0, quality: 0.91, time: time).write(to: root.appendingPathComponent("original.jpg"))
        let phone = Phone()
        phone.add(10, 1, "original.jpg", try jpeg(0, quality: 0.73, time: time))
        return (root, phone)
    }

    func testCollisionSkipsOnlyIncompatibleCaptureTimesAndEqualsFullScan() throws {
        let time = "2025:01:02 10:20:30"
        let (root, phone) = try collision(time)
        let differentTime = try jpeg(0, quality: 0.79, time: "2025:01:02 10:20:31")
        let sameTime = try jpeg(0, quality: 0.81, time: time)
        phone.add(11, 1, "other.jpg", differentTime)
        phone.add(12, 1, "renamed.jpeg", sameTime)
        phone.prefixes = [11: Data(differentTime.prefix(8192)), 12: Data(sameTime.prefix(8192))]
        let optimized = try GalaxyComparison.run(origin: root, targets: [dcim], reader: phone)
        XCTAssertEqual(phone.prefixReads, [11,12])
        XCTAssertEqual(phone.fullReads, [10,12])
        XCTAssertEqual(optimized.converted.first { $0.source == "render.jpeg" }?.destination, "Phone/DCIM/renamed.jpeg")
        phone.prefixes = [:]
        phone.fullReads = []
        let reference = try GalaxyComparison.run(origin: root, targets: [dcim], reader: phone)
        XCTAssertEqual(phone.fullReads, [10,11,12])
        XCTAssertEqual(optimized.converted.map(\.destination), reference.converted.map(\.destination))
        XCTAssertTrue(optimized.missing.isEmpty && optimized.unreadable.isEmpty)
    }

    func testCollisionDoesNotLosePendingAfterFiltering() throws {
        let time = "2025:01:02 10:20:30"
        let (root, phone) = try collision(time)
        let other = try jpeg(0, quality: 0.7, time: "2025:01:01 10:20:30")
        phone.add(11, 1, "other.jpg", other)
        phone.prefixes[11] = other
        phone.add(12, 1, ".pending-123.jpeg", try jpeg(0, quality: 0.85, time: time))
        let result = try GalaxyComparison.run(origin: root, targets: [dcim], reader: phone)
        XCTAssertEqual(phone.fullReads, [10,12])
        XCTAssertEqual(result.converted.map(\.source), ["original.jpg"])
        XCTAssertEqual(result.pending.map(\.source), ["render.jpeg"])
        XCTAssertTrue(result.missing.isEmpty && result.uncertain.isEmpty)
    }

    func testNoTimeOrUnreadablePrefixRequiresFullComparison() throws {
        for time: String? in [nil, "2025:01:02 10:20:30"] {
            let (root, phone) = try collision(time)
            phone.add(11, 1, "renamed.jpeg", try jpeg(0, quality: 0.8, time: time))
            phone.prefixes[11] = Data([0xff,0xd8,0xff])
            let report = try GalaxyComparison.run(origin: root, targets: [dcim], reader: phone)
            XCTAssertEqual(phone.prefixReads, time == nil ? [] : [11])
            XCTAssertEqual(phone.fullReads, [10,11])
            XCTAssertEqual(report.converted.count, 2)
        }
    }

    func testHeaderAloneCannotClaimMatchOrProveMissing() throws {
        let time = "2025:01:02 10:20:30"
        let (root, phone) = try collision(time)
        let other = try jpeg(1, quality: 0.73, time: time)
        phone.add(11, 1, "different.jpeg", other)
        phone.prefixes[11] = other
        let result = try GalaxyComparison.run(origin: root, targets: [dcim], reader: phone)
        XCTAssertEqual(phone.fullReads, [10,11])
        XCTAssertEqual(result.uncertain.map(\.source), ["render.jpeg"])
        XCTAssertTrue(result.missing.isEmpty)
        try jpeg(1, time: time).write(to: root.appendingPathComponent("third.jpg"))
        phone.bytes[11] = nil
        phone.prefixReads = []
        let broken = try GalaxyComparison.run(origin: root, targets: [dcim], reader: phone)
        XCTAssertTrue(phone.prefixReads.isEmpty)
        XCTAssertTrue(broken.missing.isEmpty)
        XCTAssertEqual(broken.unreadable, ["Phone/DCIM/different.jpeg"])
    }

    func testPrefixStreamNegotiationBoundsAndDigest() throws {
        let helper = try fixture().appendingPathComponent("reader")
        let bytes = Data("abc\n".utf8)
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let script = """
        #!/bin/sh
        echo '{"kind":"phone","name":"Test","prefixBytes":4}'
        echo '{"kind":"storage","id":1,"name":"Phone"}'
        echo '{"kind":"end"}'
        while read -r command; do
          case "$command" in
            "P 1 7") digest=\(hash) ;;
            "P 1 8") echo '{"kind":"unreadable"}'; continue ;;
            "P 1 9") digest=bad ;;
            "P 1 10") echo '{"kind":"bytes","size":5}'; exit 0 ;;
            *) exit 7 ;;
          esac
          echo '{"kind":"bytes","size":4}'
          echo abc
          echo '{"kind":"digest","size":4,"digest":"'"$digest"'"}'
        done
        """
        try Data(script.utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let reader = try GalaxyReader(executable: helper)
        _ = try reader.connect()
        func read(_ id: UInt32, _ size: Int64 = 10) throws -> Data? {
            try reader.imagePrefix(.init(id: id, name: "photo.jpg", folder: false, size: size), storage: 1)
        }
        XCTAssertNil(try read(6, 4))
        XCTAssertEqual(try read(7), bytes)
        XCTAssertNil(try read(8))
        XCTAssertThrowsError(try read(9))
        XCTAssertThrowsError(try read(10))
    }

    func testThreeWayCollisionUsesThreeDistinctRenamedCopies() throws {
        let root = try fixture()
        let phone = Phone()
        for i in 0..<3 {
            try jpeg(0).write(to: root.appendingPathComponent("source-\(i).jpg"))
            phone.add(UInt32(10+i), 1, "other-\(i).jpeg", try jpeg(0, quality: 0.7))
        }
        let result = try GalaxyComparison.run(origin: root, targets: [dcim], reader: phone)
        XCTAssertEqual(result.converted.count, 3)
        XCTAssertEqual(Set(result.converted.compactMap(\.destination)).count, 3)
        XCTAssertTrue(result.uncertain.isEmpty && result.missing.isEmpty && result.pending.isEmpty)
    }

    func testUnreadableOrUndecodableMediaCannotProveLoss() throws {
        let root = try fixture()
        try jpeg(1).write(to: root.appendingPathComponent("good.jpg"))
        let phone = Phone()
        phone.add(7, 1, "broken.jpg", Data([0,1]))
        for _ in 0..<2 {
            let result = try GalaxyComparison.run(origin: root, targets: [dcim], reader: phone)
            XCTAssertEqual(result.uncertain.map(\.source), ["good.jpg"])
            XCTAssertEqual(result.unreadable, ["Phone/DCIM/broken.jpg"])
            XCTAssertTrue(result.missing.isEmpty)
            phone.bytes.removeAll()
        }
    }

    func testUnreadablePendingDoesNotMaskOrdinaryConversion() throws {
        let root = try fixture()
        let data = try jpeg(0)
        try data.write(to: root.appendingPathComponent("photo.jpg"))
        let phone = Phone()
        phone.add(10, 1, ".pending-original.jpg", data)
        phone.bytes[10] = nil
        phone.add(11, 2, "photo.jpg", try jpeg(0, quality: 0.8))
        let result = try GalaxyComparison.run(origin: root, targets: [dcim, pictures], reader: phone)
        XCTAssertEqual(result.converted.map(\.source), ["photo.jpg"])
        XCTAssertEqual(result.unreadable, ["Phone/DCIM/.pending-original.jpg"])
        XCTAssertTrue(result.pending.isEmpty && result.uncertain.isEmpty && result.missing.isEmpty)
    }

    func testPendingDigestFailureWithoutMediaExtensionCannotProveLoss() throws {
        let root = try fixture()
        let phone = Phone()
        let bytes = Data("example".utf8)
        try bytes.write(to: root.appendingPathComponent("original"))
        phone.add(10, 1, ".pending", bytes)
        phone.bytes.removeAll()
        let result = try GalaxyComparison.run(origin: root, targets: [dcim], reader: phone)
        XCTAssertEqual(result.uncertain.map(\.source), ["original"])
        XCTAssertTrue(result.pending.isEmpty && result.missing.isEmpty)
    }

    private func frameHelper(_ root: URL, script: String) throws -> URL {
        let url = root.appendingPathComponent("frame-reader")
        try Data(("#!/bin/sh\n" + script + "\n").utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }

    func testConcurrentFrameResultsStayInTimeOrder() throws {
        let root = try fixture()
        let helper = try frameHelper(root, script: """
        while [ "$1" != "-ss" ] && [ "$#" -gt 1 ]; do shift; done
        case "$2" in
          15.0) sleep 0.1; char=A ;;
          50.0) char=B ;;
          85.0) char=C ;;
          *) exit 8 ;;
        esac
        /usr/bin/head -c 16384 /dev/zero | LC_ALL=C /usr/bin/tr '\\000' "$char"
        """)
        let expected = [65,66,67].map { [UInt8](repeating: UInt8($0), count: 128 * 128) }
        for parallelism in [1, 2, 3] {
            let frames = try GalaxyMedia.movieFrames(root, helper: helper, duration: 100, parallelism: parallelism)
            XCTAssertTrue(frames == expected)
        }
    }

    func testMalformedVideoHelperCannotProduceAComparison() throws {
        let root = try fixture()
        for (limit,status) in [(16383,0), (16385,0), (16384,1)] {
            let helper = try frameHelper(root, script: "/usr/bin/head -c \(limit) /dev/zero; exit \(status)")
            XCTAssertNil(try GalaxyMedia.movieFrames(root, helper: helper, duration: 10, parallelism: 3))
        }
    }

    @MainActor
    func testCancelledFrameBatchStopsBeforeReturningPixels() async throws {
        let root = try fixture()
        let helper = try frameHelper(root, script: "exec /bin/sleep 5")
        let task = Task.detached { try GalaxyMedia.movieFrames(root, helper: helper, duration: 10, parallelism: 3) }
        try await Task.sleep(for: .milliseconds(150))
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancelled frame batch returned")
        } catch is CancellationError {}
    }

    func testVideoUsesWeakestFrameAndRejectsDurationMismatch() throws {
        let gradient = (0..<(128*128)).map { UInt8($0 % 128) }
        let inverted = gradient.map { 255 - $0 }
        let movie = GalaxyMedia(frames: [gradient,gradient,gradient], aspect: 1, timestamp: nil, duration: 3)
        let edit = GalaxyMedia(frames: [gradient,inverted,gradient], aspect: 1, timestamp: nil, duration: 3)
        let longer = GalaxyMedia(frames: movie.frames, aspect: 1, timestamp: nil, duration: 5)
        XCTAssertGreaterThan(try XCTUnwrap(movie.similarity(to: movie)), 0.99)
        XCTAssertLessThan(try XCTUnwrap(movie.similarity(to: edit)), 0.9)
        XCTAssertNil(try movie.similarity(to: longer))
    }

    func testMediaWireReadsNewlinesAndRejectsDigestMismatch() throws {
        let root = try fixture()
        let helper = root.appendingPathComponent("reader")
        let bytes = Data("abc\n".utf8)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let script = """
        #!/bin/sh
        while read -r command; do
          case "$command" in
            "R 1 7") digest=\(digest) ;;
            "R 1 8") digest=bad ;;
            *) exit 7 ;;
          esac
          echo '{"kind":"bytes","size":4}'
          echo abc
          echo '{"kind":"digest","size":4,"digest":"'"$digest"'"}'
        done
        """
        try Data(script.utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let reader = try GalaxyReader(executable: helper)
        let path = root.appendingPathComponent("received")
        try Data().write(to: path)
        let sink = try FileHandle(forWritingTo: path)
        defer { try? sink.close() }
        XCTAssertTrue(try reader.read(.init(id: 7, name: "a", folder: false, size: 4), storage: 1, into: sink))
        XCTAssertEqual(try Data(contentsOf: path), bytes)
        XCTAssertThrowsError(try reader.read(.init(id: 8, name: "b", folder: false, size: 4), storage: 1, into: sink))
    }

    func testRealHEICCopiesAcrossTwoFolders() throws {
        let library = URL(fileURLWithPath: "/System/Library/Desktop Pictures/.thumbnails")
        guard let photos = try? FileManager.default.contentsOfDirectory(at: library, includingPropertiesForKeys: nil)
            .filter({ $0.pathExtension == "heic" }).prefix(8), photos.count == 8 else { throw XCTSkip("No HEIC samples") }
        let root = try fixture()
        let phone = Phone()
        let data = try photos.map { try Data(contentsOf: $0) }
        for i in 0..<256 {
            let bytes = data[i % 8]
            let name = "\(i).heic"
            try bytes.write(to: root.appendingPathComponent(name))
            if i != 101 { phone.add(UInt32(i+10), i % 2 == 0 ? 1 : 2, name, bytes) }
        }
        let report = try GalaxyComparison.run(origin: root, targets: [dcim, pictures], reader: phone)
        XCTAssertEqual(report.matched.count, 255)
        XCTAssertEqual(report.missing.map(\.source), ["101.heic"])
        XCTAssertTrue(report.uncertain.isEmpty)
    }
}
