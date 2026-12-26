import Foundation
import ImageIO
import AVFoundation
import CoreGraphics

enum GalaxyMediaKind: Hashable {
    case image, movie

    init?(_ name: String) {
        switch (name as NSString).pathExtension.lowercased() {
        case "jpg","jpeg","png","heic","heif","tif","tiff","webp","avif","bmp","gif","dng","arw","cr2","cr3","nef","raf","orf","rw2","raw":
            self = .image
        case "mov","mp4","m4v","3gp","avi","webm","mkv","mpg","mpeg","mts","m2ts","wmv":
            self = .movie
        default: return nil
        }
    }
}

struct GalaxyMedia {
    let frames: [[UInt8]]
    let aspect: Double
    let timestamp: String?
    let duration: Double
    var color: [UInt8] = []
    static var defaultHelper: URL { Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/PhotoMasterGalaxyFrames") }
    static let side = 128
    static let samples = [0.15, 0.50, 0.85]

    // A partial image can provide positive evidence of a different capture
    // time. Never use the TIFF fallback from an incomplete metadata block.
    static func originalTime(inPrefix data: Data) -> String? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any],
              let date = exif[kCGImagePropertyExifDateTimeOriginal] as? String,
              date.wholeMatch(of: /[0-9]{4}:[0-9]{2}:[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}/) != nil
        else { return nil }
        return date
    }

    static func image(_ url: URL) -> Self? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              CGImageSourceGetStatus(source) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: side * 2
              ] as CFDictionary) else { return nil }
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        let date = (exif?[kCGImagePropertyExifDateTimeOriginal] ?? tiff?[kCGImagePropertyTIFFDateTime]) as? String
        var rgba = [UInt8](repeating: 0, count: side * side * 4)
        let ok = rgba.withUnsafeMutableBytes { bytes in
            guard let canvas = CGContext(data: bytes.baseAddress, width: side, height: side, bitsPerComponent: 8,
                                         bytesPerRow: side * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            canvas.interpolationQuality = .high
            canvas.draw(thumb, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard ok else { return nil }
        var gray = [UInt8](), color = [UInt8]()
        for i in stride(from: 0, to: rgba.count, by: 4) {
            let luma = Int(rgba[i]) * 77 + Int(rgba[i+1]) * 150 + Int(rgba[i+2]) * 29
            gray.append(UInt8(luma >> 8))
            if i % 32 == 0 { color.append(contentsOf: rgba[i...i+2]) }
        }
        return Self(frames: [gray], aspect: Double(thumb.width)/Double(thumb.height), timestamp: date,
                    duration: 0, color: color)
    }

    // An edited MOV may carry a different QuickTime user metadata date on
    // export. Compare the movie header creation time on both sides first.
    private static func movieTime(_ url: URL) -> String? {
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        func number(_ width: Int) -> UInt64? {
            guard let data = try? file.read(upToCount: width), data.count == width else { return nil }
            return data.reduce(0) { $0 << 8 | UInt64($1) }
        }
        guard var end = try? file.seekToEnd() else { return nil }
        var offset: UInt64 = 0
        var inMovie = false
        for _ in 0..<256 {
            guard end - offset >= 8, (try? file.seek(toOffset: offset)) != nil,
                  var size = number(4), let type = number(4) else { return nil }
            var header: UInt64 = 8
            if size == 1 {
                guard let extended = number(8) else { return nil }
                size = extended
                header = 16
            }
            guard size >= header, size <= end - offset else { return nil }
            if type == 0x6D6F6F76 && !inMovie { // moov
                end = offset + size
                offset += header
                inMovie = true
            } else if type == 0x6D766864 && inMovie { // mvhd
                guard let flags = number(4), flags >> 24 <= 1 else { return nil }
                let width = flags >> 24 == 1 ? 8 : 4
                guard size >= header + 4 + UInt64(width), let date = number(width), date > 0 else { return nil }
                return "mvhd-" + String(date)
            } else { offset += size }
        }
        return nil
    }

    static func movie(_ url: URL, helper: URL) throws -> Self? {
        // AVFoundation reads the MOV timeline even when it cannot render a
        // Google Photos VP9 stream. The packaged offline decoder handles pixels.
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let track = asset.tracks(withMediaType: .video).first else { return nil }
        let duration = track.timeRange.duration.seconds
        let size = track.naturalSize.applying(track.preferredTransform)
        guard duration.isFinite, duration > 0, size.width != 0, size.height != 0 else { return nil }
        let time = movieTime(url) ?? asset.creationDate?.dateValue.map { String(Int($0.timeIntervalSince1970.rounded())) }
        // Independent seeks may finish out of order. Keep a fixed, small
        // batch per movie and always consume it in presentation order.
        let info = ProcessInfo.processInfo
        let parallel = info.activeProcessorCount >= 6 && info.physicalMemory >= 12 * 1024 * 1024 * 1024 &&
            max(abs(size.width), abs(size.height)) <= 4096
        guard let frames = try movieFrames(url, helper: helper, duration: duration,
                                           parallelism: parallel ? 3 : 1) else { return nil }
        return Self(frames: frames, aspect: abs(size.width / size.height), timestamp: time, duration: duration)
    }

    private struct FrameRequest {
        let process: Process
        let pipe: Pipe
        let done: DispatchSemaphore
        let deadline: ContinuousClock.Instant

        func pixels() throws -> [UInt8]? {
            // One extra byte detects a malformed decoder response.
            var bytes = [UInt8](repeating: 0, count: side * side + 1)
            var offset = 0
            let fd = pipe.fileHandleForReading.fileDescriptor
            while offset < bytes.count {
                try Task.checkCancellation()
                guard ContinuousClock.now < deadline else { return nil }
                var desc = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let ready = poll(&desc, 1, 100)
                if ready == 0 || (ready < 0 && errno == EINTR) { continue }
                guard ready > 0 else { return nil }
                let count = bytes.withUnsafeMutableBytes {
                    Darwin.read(fd, $0.baseAddress!.advanced(by: offset), $0.count - offset)
                }
                if count < 0 && errno == EINTR { continue }
                if count == 0 { break }
                guard count > 0 else { return nil }
                offset += count
            }
            guard offset == side * side else { return nil }
            while done.wait(timeout: .now() + .milliseconds(50)) != .success {
                try Task.checkCancellation()
                guard ContinuousClock.now < deadline else { return nil }
            }
            guard process.terminationReason == .exit, process.terminationStatus == 0 else { return nil }
            bytes.removeLast()
            return bytes
        }
    }

    static func movieFrames(_ url: URL, helper: URL, duration: Double, parallelism: Int) throws -> [[UInt8]]? {
        guard duration.isFinite, duration > 0, (1...samples.count).contains(parallelism) else { return nil }
        var frames = [[UInt8]]()
        for start in stride(from: 0, to: samples.count, by: parallelism) {
            var requests = [FrameRequest]()
            defer {
                for request in requests where request.process.isRunning { request.process.terminate() }
            }
            for part in samples.dropFirst(start).prefix(parallelism) {
                try Task.checkCancellation()
                let process = Process()
                process.executableURL = helper
                process.arguments = ["-nostdin","-v","error","-threads","2","-protocol_whitelist","file",
                                     "-ss",String(duration * part),"-i",url.path,"-map","0:v:0","-frames:v","1",
                                     "-filter_threads","1","-vf","scale=\(side):\(side):flags=area",
                                     "-pix_fmt","gray","-threads","1","-f","rawvideo","pipe:1"]
                let pipe = Pipe()
                process.standardOutput = pipe
                process.standardError = FileHandle.nullDevice
                process.standardInput = FileHandle.nullDevice
                let done = DispatchSemaphore(value: 0)
                process.terminationHandler = { _ in done.signal() }
                do { try process.run() } catch { return nil }
                requests.append(FrameRequest(process: process, pipe: pipe, done: done,
                                             deadline: .now + .seconds(20)))
            }
            for request in requests {
                guard let pixels = try request.pixels() else { return nil }
                frames.append(pixels)
            }
        }
        return frames
    }

    // Pearson correlation on orientation-corrected luma. Permit modest,
    // centered crops (common for stabilized motion photos), never arbitrary warps.
    private static func correlation(_ a: [UInt8], _ b: [UInt8], scale: Double, dx: Double, dy: Double, step: Int) -> Double {
        var x = 0.0, y = 0.0, xx = 0.0, yy = 0.0, xy = 0.0, n = 0.0
        let mid = Double(side - 1) / 2
        for j in stride(from: 2, to: side - 2, by: step) {
            let v = (Double(j) - mid) * scale + mid + dy
            guard v >= 0, v < Double(side-1) else { continue }
            let r = Int(v), fv = v - Double(r)
            for i in stride(from: 2, to: side - 2, by: step) {
                let u = (Double(i) - mid) * scale + mid + dx
                guard u >= 0, u < Double(side-1) else { continue }
                let c = Int(u), fu = u - Double(c), k = r * side + c
                let m = Double(a[j * side + i])
                let top = Double(b[k]) * (1-fu) + Double(b[k+1]) * fu
                let bottom = Double(b[k+side]) * (1-fu) + Double(b[k+side+1]) * fu
                let z = top * (1-fv) + bottom * fv
                x += m; y += z; xx += m*m; yy += z*z; xy += m*z; n += 1
            }
        }
        let vx = xx - x*x/n, vy = yy - y*y/n
        guard vx > n*4, vy > n*4 else { return -1 }
        return min(1, (xy - x*y/n) / sqrt(vx * vy))
    }

    func similarity(to other: Self) throws -> Double? {
        guard frames.count == other.frames.count, abs(aspect / other.aspect - 1) < 0.035,
              abs(duration - other.duration) < 0.12 else { return nil }
        if !color.isEmpty && color.count == other.color.count {
            let error = zip(color, other.color).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
            if error > color.count * 15 { return 0 }
        }
        var weakest = 1.0
        for (a,b) in zip(frames,other.frames) {
            try Task.checkCancellation()
            var score = Self.correlation(a,b,scale:1,dx:0,dy:0,step:1)
            if frames.count > 1 && score < 0.97 {
                var best = (score,1.0,0.0,0.0)
                for scale in [0.9, 1/1.1, 0.95, 1.0, 1.05, 1.1] {
                    for dx in [-2.0, 0, 2] {
                        for dy in [-2.0, 0, 2] {
                            let value = Self.correlation(a,b,scale:scale,dx:dx,dy:dy,step:4)
                            if value > best.0 { best = (value,scale,dx,dy) }
                        }
                    }
                }
                if best.0 > 0.78 {
                    let center = best
                    for scale in [center.1 - 0.01, center.1, center.1 + 0.01] {
                        for dx in stride(from: center.2-1, through: center.2+1, by: 0.5) {
                            for dy in stride(from: center.3-1, through: center.3+1, by: 0.5) {
                                let value = Self.correlation(a,b,scale:scale,dx:dx,dy:dy,step:3)
                                if value > best.0 { best = (value,scale,dx,dy) }
                            }
                        }
                    }
                }
                score = max(score, Self.correlation(a,b,scale:best.1,dx:best.2,dy:best.3,step:1))
            }
            weakest = min(score, weakest)
            if weakest < 0.8 { break }
        }
        return weakest
    }
}
