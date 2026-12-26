import AppKit
import SwiftUI
import PhotoMasterLocalization

enum WorkspaceColor {
    private static func adaptive(_ light: Int, _ dark: Int) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let rgb = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: 1)
        })
    }

    static let sidebar = adaptive(0xECEEF3, 0x16181E)
    static let canvas = adaptive(0xFFFFFF, 0x111318)
    static let card = adaptive(0xF6F7FA, 0x1B1E26)
    static let ink = adaptive(0x1A1C22, 0xECEEF4)
    static let muted = adaptive(0x555B68, 0x9BA1AE)
    static let line = adaptive(0xD9DCE4, 0x2D313B)
    static let accent = adaptive(0x005EB5, 0x77ACFF)
    static let onAccent = adaptive(0xFFFFFF, 0x00244D)
    static let ok = adaptive(0x0B461E, 0x0B461E)
    static let onWarning = adaptive(0x5C2E00, 0x5C2E00)
    static let danger = adaptive(0xB51C18, 0xFFB4AC)
    static let onDanger = adaptive(0xFFFFFF, 0x620006)
}

extension View {
    func workspaceCard(selected: Bool = false, padding: CGFloat = 16) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return self.padding(padding).frame(maxWidth: .infinity, alignment: .leading)
            .background(WorkspaceColor.card, in: shape)
            .overlay(shape.strokeBorder(selected ? WorkspaceColor.accent : WorkspaceColor.line,
                                        lineWidth: selected ? 2 : 1).allowsHitTesting(false))
    }
}

struct AppearanceButton: View {
    @Environment(\.colorScheme) private var scheme
    @Binding var override: ColorScheme?

    var body: some View {
        Button {
            override = scheme == .dark ? .light : .dark
        } label: {
            Image(systemName: "circle.lefthalf.filled").frame(width: 14, height: 16)
        }
        .buttonStyle(PhotoReviewButtonStyle())
        .accessibilityLabel(AppL10n.message("workspace.theme"))
        .help(AppL10n.message("workspace.theme"))
    }
}

struct WorkspaceBadge: View {
    let title: String
    let symbol: String
    var warning = false

    init(_ title: String, symbol: String, warning: Bool = false) {
        self.title = title
        self.symbol = symbol
        self.warning = warning
    }

    var body: some View {
        Label(title, systemImage: symbol)
            .font(.caption.weight(.semibold))
            .foregroundStyle(warning ? WorkspaceColor.onWarning : WorkspaceColor.ok)
            .padding(.horizontal, 9).padding(.vertical, 4)
            .background(warning ? Color(red: 1, green: 0.886, blue: 0.769)
                                : Color(red: 0.827, green: 0.949, blue: 0.863), in: Capsule())
    }
}

struct WorkspaceSearch: View {
    let title: String
    @Binding var query: String

    init(_ title: String, text: Binding<String>) {
        self.title = title
        self._query = text
    }

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass").foregroundStyle(WorkspaceColor.muted).accessibilityHidden(true)
            TextField(title, text: $query).textFieldStyle(.plain)
        }
        .padding(9)
        .background(WorkspaceColor.canvas, in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(WorkspaceColor.line).allowsHitTesting(false))
    }
}

struct WorkspaceSplit<Sidebar: View, Toolbar: View, Detail: View>: View {
    @ViewBuilder let sidebar: () -> Sidebar
    @ViewBuilder let toolbar: () -> Toolbar
    @ViewBuilder let detail: () -> Detail

    var body: some View {
        HSplitView {
            VStack(alignment: .leading, spacing: 10) {
                sidebar()
            }
            .padding(.horizontal, 10).padding(.vertical, 12)
            .frame(minWidth: 220, idealWidth: 250, maxWidth: 340, maxHeight: .infinity, alignment: .topLeading)
            .background(WorkspaceColor.sidebar)
            VStack(alignment: .leading, spacing: 0) {
                toolbar()
                Divider()
                ScrollView {
                    detail().padding(20).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .frame(minWidth: 360, maxHeight: .infinity, alignment: .topLeading)
        }
    }
}
