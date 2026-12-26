import CoreGraphics
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

private let maximumInputBytes = 128 * 1024 * 1024
private let maximumPixels: UInt64 = 100_000_000
private let maximumOutputBytes = 8 * 1024 * 1024
private let thumbnailPixelSize = 512

private enum PreviewError: Error, CustomStringConvertible {
    case inputTooLarge
    case unsupportedFormat
    case sourceUnavailable
    case noImages
    case typeUnavailable
    case invalidImage
    case dimensionsUnavailable
    case pixelLimitExceeded
    case thumbnailFailed
    case outputTooLarge

    var description: String {
        switch self {
        case .inputTooLarge: "encoded image exceeds the input byte limit"
        case .unsupportedFormat: "ImageIO type is not in the preview allowlist"
        case .sourceUnavailable: "ImageIO could not create an image source"
        case .noImages: "Image source contains no images"
        case .typeUnavailable: "Image source type is unavailable"
        case .invalidImage: "ImageIO could not read a valid image"
        case .dimensionsUnavailable: "image dimensions are unavailable"
        case .pixelLimitExceeded: "image dimensions exceed the pixel limit"
        case .thumbnailFailed: "ImageIO thumbnail decoding failed"
        case .outputTooLarge: "encoded thumbnail exceeds the output byte limit"
        }
    }
}

private func setResourceLimits() throws {
    var cpuLimit = rlimit(rlim_cur: 8, rlim_max: 9)
    guard setrlimit(RLIMIT_CPU, &cpuLimit) == 0 else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno),
                      userInfo: [NSLocalizedDescriptionKey: "CPU resource limit unavailable"])
    }
}

private func readBoundedInput() throws -> Data {
    var input = Data()
    while true {
        let remainingWithSentinel = maximumInputBytes - input.count + 1
        let chunk = try FileHandle.standardInput.read(upToCount: min(1024 * 1024, remainingWithSentinel)) ?? Data()
        if chunk.isEmpty { break }
        input.append(chunk)
        if input.count > maximumInputBytes { throw PreviewError.inputTooLarge }
    }
    guard !input.isEmpty else { throw PreviewError.invalidImage }
    return input
}

private func bigEndianUInt32(_ data: Data, at offset: Int) -> UInt32 {
    (UInt32(data[offset]) << 24)
        | (UInt32(data[offset + 1]) << 16)
        | (UInt32(data[offset + 2]) << 8)
        | UInt32(data[offset + 3])
}

private func bigEndianUInt16(_ data: Data, at offset: Int) -> UInt16 {
    (UInt16(data[offset]) << 8) | UInt16(data[offset + 1])
}

private func jpegDimensions(_ data: Data) -> (width: UInt64, height: UInt64)? {
    guard data.count >= 4, data[0] == 0xff, data[1] == 0xd8 else { return nil }
    var offset = 2
    while offset < data.count {
        while offset < data.count, data[offset] == 0xff { offset += 1 }
        guard offset < data.count else { return nil }
        let marker = data[offset]
        offset += 1
        if marker == 0xd9 || marker == 0xda { return nil }
        if marker == 0x01 || (0xd0...0xd7).contains(marker) { continue }
        guard offset + 2 <= data.count else { return nil }
        let segmentLength = Int(bigEndianUInt16(data, at: offset))
        guard segmentLength >= 2, segmentLength <= data.count - offset else { return nil }
        let isStartOfFrame = [UInt8(0xc0), 0xc1, 0xc2, 0xc3, 0xc5, 0xc6, 0xc7,
                              0xc9, 0xca, 0xcb, 0xcd, 0xce, 0xcf].contains(marker)
        if isStartOfFrame {
            guard segmentLength >= 7 else { return nil }
            let height = UInt64(bigEndianUInt16(data, at: offset + 3))
            let width = UInt64(bigEndianUInt16(data, at: offset + 5))
            return (width, height)
        }
        offset += segmentLength
    }
    return nil
}

private func preflightKnownDimensions(_ input: Data) throws {
    let pngSignature: [UInt8] = [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]
    if input.count >= 24, Array(input.prefix(8)) == pngSignature,
       Array(input[12..<16]) == Array("IHDR".utf8) {
        let width = UInt64(bigEndianUInt32(input, at: 16))
        let height = UInt64(bigEndianUInt32(input, at: 20))
        let (pixels, overflow) = width.multipliedReportingOverflow(by: height)
        guard width > 0, height > 0, !overflow, pixels <= maximumPixels else {
            throw PreviewError.pixelLimitExceeded
        }
    }
    if let dimensions = jpegDimensions(input) {
        let (pixels, overflow) = dimensions.width.multipliedReportingOverflow(by: dimensions.height)
        guard dimensions.width > 0, dimensions.height > 0, !overflow, pixels <= maximumPixels else {
            throw PreviewError.pixelLimitExceeded
        }
    }
}

private func isHEICBrand(_ input: Data) -> Bool {
    guard input.count >= 16, Array(input[4..<8]) == Array("ftyp".utf8) else { return false }
    let heicBrands: [[UInt8]] = ["heic", "heix", "hevc", "hevx"].map { Array($0.utf8) }
    let brandEnd = min(input.count, Int(bigEndianUInt32(input, at: 0)))
    guard brandEnd >= 12 else { return false }
    var offset = 8
    while offset + 4 <= brandEnd {
        if heicBrands.contains(Array(input[offset..<(offset + 4)])) { return true }
        offset += 4
    }
    return false
}

private func comparisonPixels(from input: Data) throws -> Data {
    try preflightKnownDimensions(input)
    guard let source = CGImageSourceCreateWithData(input as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { throw PreviewError.sourceUnavailable }
    guard CGImageSourceGetCount(source) > 0 else { throw PreviewError.noImages }
    guard CGImageSourceGetCount(source) == 1 else { throw PreviewError.unsupportedFormat }
    guard let type = CGImageSourceGetType(source) as String? else { throw PreviewError.typeUnavailable }
    guard [UTType.jpeg.identifier, UTType.png.identifier, UTType.heic.identifier].contains(type) else { throw PreviewError.unsupportedFormat }
    guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.uint64Value,
          let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.uint64Value,
          let depth = (properties[kCGImagePropertyDepth] as? NSNumber)?.intValue else { throw PreviewError.dimensionsUnavailable }
    guard width > 0,height > 0 else { throw PreviewError.invalidImage }
    guard width <= maximumPixels / height else { throw PreviewError.pixelLimitExceeded }
    let maxDepth = type == UTType.heic.identifier ? 10 : 8
    guard depth <= maxDepth, !(properties[kCGImagePropertyIsFloat] as? Bool ?? false),
          !(properties[kCGImagePropertyHasAlpha] as? Bool ?? false) else {
        throw PreviewError.unsupportedFormat
    }
    // Visual candidates always require manual user review and are never auto-deleted,
    // so HEIC/JPEG files carrying iPhone HDR Gain Map or Portrait Depth auxiliary data
    // are allowed for visual candidate matching and clearly flagged in preview metadata.
    let options: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: 512,
        kCGImageSourceShouldCache: false,
    ]
    guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
          let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { throw PreviewError.invalidImage }
    // Aspect ratio is recorded separately. A 128-square detail grid bounds IPC/cache
    // and permits the eight discrete orientation transformations without padding.
    var rgba = [UInt8](repeating: 0, count: 128 * 128 * 4)
    let ok = rgba.withUnsafeMutableBytes { buffer -> Bool in
        guard let context = CGContext(data: buffer.baseAddress, width: 128, height: 128,
            bitsPerComponent: 8, bytesPerRow: 128 * 4, space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: 128, height: 128))
        return true
    }
    guard ok else { throw PreviewError.invalidImage }
    let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
    guard (1...8).contains(orientation) else { throw PreviewError.invalidImage }
    let swapped = (5...8).contains(orientation)
    var output = Data("PMRGB001".utf8)
    for dimension in [swapped ? height : width, swapped ? width : height] {
        var value = UInt32(dimension).bigEndian
        withUnsafeBytes(of: &value) { output.append(contentsOf: $0) }
    }
    for i in stride(from: 0, to: rgba.count, by: 4) { output.append(contentsOf: rgba[i..<i+3]) }
    return output
}

private func sandboxProbe() throws -> Data {
    let probePath = "/tmp/photomaster-preview-sandbox-\(getpid())"
    let fileDescriptor = open(probePath, O_WRONLY | O_CREAT | O_EXCL, S_IRUSR | S_IWUSR)
    if fileDescriptor >= 0 {
        _ = close(fileDescriptor)
        _ = unlink(probePath)
    }
    let fileWriteDenied = fileDescriptor < 0

    let socketDescriptor = socket(AF_INET, SOCK_STREAM, 0)
    var networkDenied = socketDescriptor < 0
    if socketDescriptor >= 0 {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(9).bigEndian
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let connectResult = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(socketDescriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        networkDenied = connectResult == -1 && (errno == EPERM || errno == EACCES)
        _ = close(socketDescriptor)
    }

    return try JSONSerialization.data(withJSONObject: [
        "file_write_denied": fileWriteDenied,
        "network_denied": networkDenied,
    ], options: [.sortedKeys])
}

private func run() throws {
    _ = alarm(10)
    try setResourceLimits()
    let arguments = Array(CommandLine.arguments.dropFirst())
    switch arguments {
    case ["--sandbox-probe"]:
        try FileHandle.standardOutput.write(contentsOf: sandboxProbe())
    case ["--compare-rgb"]:
        let pixels = try comparisonPixels(from: readBoundedInput())
        try FileHandle.standardOutput.write(contentsOf: pixels)
    default:
        throw NSError(domain: "PhotoMasterComparisonHelper", code: 2,
                      userInfo: [NSLocalizedDescriptionKey: "expected --sandbox-probe or --compare-rgb"])
    }
}

do {
    try run()
} catch {
    let message = Array("PhotoMasterComparisonHelper: \(error)\n".utf8)
    message.withUnsafeBytes { bytes in
        guard let baseAddress = bytes.baseAddress else { return }
        var written = 0
        while written < bytes.count {
            let result = Darwin.write(STDERR_FILENO, baseAddress.advanced(by: written), bytes.count - written)
            if result > 0 {
                written += result
            } else if result == -1 && errno == EINTR {
                continue
            } else {
                break
            }
        }
    }
    if let failure=error as? PreviewError {
        switch failure {
        case .unsupportedFormat,.inputTooLarge,.pixelLimitExceeded: Darwin._exit(61)
        default: Darwin._exit(62)
        }
    }
    Darwin._exit(1)
}
