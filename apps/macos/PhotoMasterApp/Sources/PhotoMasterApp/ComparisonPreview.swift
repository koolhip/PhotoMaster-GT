import AppKit
import ImageIO
import SwiftUI
import PhotoMasterLocalization

struct ComparisonPreviewMetadata: Equatable, Sendable {
    let width: Int
    let height: Int
    let format: String
    let hasHDR: Bool
    let hasDepth: Bool
    let bitDepth: Int

    var resolutionLabel: String { "\(width)×\(height)" }

    static func parse(fromPNG data: Data) -> ComparisonPreviewMetadata? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let png = props[kCGImagePropertyPNGDictionary] as? [CFString: Any],
              let desc = png[kCGImagePropertyPNGDescription] as? String,
              desc.hasPrefix("PMMETA:") else { return nil }
        let raw = Data(desc.dropFirst("PMMETA:".count).utf8)
        guard let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
              let width = obj["w"] as? Int, let height = obj["h"] as? Int,
              width > 0, height > 0,
              let format = obj["fmt"] as? String else { return nil }
        return ComparisonPreviewMetadata(
            width: width,
            height: height,
            format: format,
            hasHDR: obj["hdr"] as? Bool ?? false,
            hasDepth: obj["depth"] as? Bool ?? false,
            bitDepth: obj["bits"] as? Int ?? 8
        )
    }
}

struct DecodedPreview: Sendable {
    let image: CGImage
    let metadata: ComparisonPreviewMetadata?

    init?(png: Data, compact: Bool) {
        guard let source = CGImageSourceCreateWithData(png as CFData, nil),
              CGImageSourceGetStatus(source) == .statusComplete else { return nil }
        let options: [CFString: Any] = [kCGImageSourceShouldCacheImmediately: true]
        guard let image = CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary) else { return nil }
        self.image = image
        metadata = compact ? nil : ComparisonPreviewMetadata.parse(fromPNG: png)
    }
}

struct ComparisonPreview: View {
    let root:URL
    let relative:String
    var height:CGFloat=190
    var request:ComparisonPreviewRequest?=nil
    var onReady:(Bool)->Void={ _ in }
    var onMetadata:(ComparisonPreviewMetadata?)->Void={ _ in }
    var compact=false
    @State private var image:NSImage?
    @State private var loading=false
    @State private var loadID=UUID()
    private struct Identity:Hashable { let request:ComparisonPreviewRequest?;let path:String;let compact:Bool }
    var body:some View {
        VStack {
            if let image { Image(nsImage:image).resizable().scaledToFit().frame(height:height) }
            else if loading && compact { Color.clear.frame(height:height) }
            else if loading { ProgressView().frame(height:height) }
            else if compact { Image(systemName:"photo").foregroundStyle(.secondary).frame(height:height).accessibilityLabel(AppL10n.text("p8b51a7901474", source: "미리보기를 불러오지 못했습니다")) }
            else { Text(AppL10n.text("p8b51a7901474", source: "미리보기를 불러오지 못했습니다")).font(.caption).foregroundStyle(.secondary).frame(height:height) }
        }.frame(maxWidth:.infinity)
            .task(id:Identity(request:request,path:root.path+"/"+relative,compact:compact),
                  priority:compact ? .utility : .userInitiated) { await load() }
            .onDisappear { loadID=UUID();image=nil;loading=false;onReady(false);onMetadata(nil) }
    }
    @MainActor private func load() async {
        let id=UUID();loadID=id;image=nil;loading=true;onReady(false);onMetadata(nil)
        defer { if loadID == id { loading=false } }
        do {
            let value:ComparisonPreviewRequest
            if let request { value=request }
            else {
                let helper=Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/PhotoMasterPreviewHelper.app/Contents/MacOS/PhotoMasterPreviewHelper")
                let job=Task.detached(priority:.userInitiated) {
                    let access=root.startAccessingSecurityScopedResource()
                    defer { if access { root.stopAccessingSecurityScopedResource() } }
                    let handle=try OrganizationRoot(root)
                    return ComparisonPreviewRequest(sessionID:UUID(uuidString:"00000000-0000-0000-0000-000000000000")!,root:root,rootIdentity:handle.identity,
                        file:try handle.snapshot(relative,root:0),helper:helper)
                }
                value=try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
            }
            let data=try await ComparisonPreviewStore.shared.data(for:value)
            try Task.checkCancellation()
            guard loadID == id else { return }
            let compact = compact
            let decode = Task.detached(priority:compact ? .utility : .userInitiated) {
                try Task.checkCancellation()
                return DecodedPreview(png:data,compact:compact)
            }
            let decoded = try await withTaskCancellationHandler { try await decode.value } onCancel: { decode.cancel() }
            try Task.checkCancellation()
            guard loadID == id, let decoded else { return }
            image=NSImage(cgImage:decoded.image,size:.zero)
            onMetadata(decoded.metadata);onReady(true)
        } catch { if loadID == id { image=nil;onMetadata(nil);onReady(false) } }
    }
}

struct PhotoMetadataBadges: View {
    let metadata: ComparisonPreviewMetadata?
    let fileSize: Int64

    var body: some View {
        HStack(spacing: 6) {
            if let metadata {
                Text("\(metadata.format) · \(metadata.resolutionLabel) · \(FolderAnalysis.formattedBytes(UInt64(clamping: fileSize)))")
                    .font(.caption).fontWeight(.medium).foregroundStyle(.secondary).monospacedDigit()
                if metadata.hasHDR {
                    badge("HDR", tint: .orange)
                }
                if metadata.hasDepth {
                    badge(AppL10n.text("review.badgeDepth", source: "인물 깊이"), tint: .blue)
                }
                if metadata.bitDepth > 8 {
                    badge("\(metadata.bitDepth)-bit", tint: .purple)
                }
            } else {
                Text(FolderAnalysis.formattedBytes(UInt64(clamping: fileSize)))
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
        }
    }

    private func badge(_ title: String, tint: Color) -> some View {
        Text(title)
            .font(.system(size: 10, weight: .semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(tint.opacity(0.16), in: Capsule())
            .foregroundStyle(tint)
    }
}
