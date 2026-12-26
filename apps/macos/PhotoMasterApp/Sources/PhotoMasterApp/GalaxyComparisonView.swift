import AppKit
import SwiftUI
import PhotoMasterLocalization

struct GalaxyComparisonView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var origin: URL?
    @State private var session = GalaxySession()
    @State private var model = ""
    @State private var roots: [GalaxyFolder] = []
    @State private var trail: [GalaxyFolder] = []
    @State private var visible: [GalaxyFolder] = []
    @State private var targets: [GalaxyFolder] = []
    @State private var error: String?
    @State private var operation: Task<Void, Never>?
    @State private var progress = ""
    @State private var report: GalaxyReport?
    @State private var tab = 0

    init(origin: URL?) { _origin = State(initialValue: origin) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label(AppL10n.message("galaxy.title"), systemImage: "iphone.gen2").font(.title2.bold())
                Spacer()
                WorkspaceBadge(AppL10n.message("galaxy.readOnly"), symbol: "lock")
            }
            HStack {
                Image(systemName: "externaldrive")
                Text(origin?.path ?? AppL10n.message("galaxy.source"))
                    .lineLimit(1).truncationMode(.middle).help(origin?.path ?? "")
                Spacer()
                if report == nil {
                    Button(AppL10n.message("galaxy.source")) {
                        let picker = NSOpenPanel()
                        picker.canChooseFiles = false
                        picker.canChooseDirectories = true
                        picker.allowsMultipleSelection = false
                        picker.canCreateDirectories = false
                        if picker.runModal() == .OK, let url = picker.url { origin = url }
                    }.disabled(operation != nil).accessibilityIdentifier("galaxy-origin")
                }
            }.workspaceCard(padding: 10)
            if let report { results(report) }
            else if roots.isEmpty {
                Spacer()
                Image(systemName: "cable.connector").font(.system(size: 38)).foregroundStyle(WorkspaceColor.accent)
                    .frame(maxWidth: .infinity)
                Text(AppL10n.message("galaxy.connect")).multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity).padding(.horizontal, 40)
                Spacer()
            } else {
                browser.disabled(operation != nil)
            }
            if let error, error != AppL10n.message("galaxy.connect") {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(WorkspaceColor.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(AppL10n.message("galaxy.scope")).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            HStack {
                Button(AppL10n.message("galaxy.close")) { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if let operation {
                    ProgressView().controlSize(.small)
                    Text(progress).monospacedDigit()
                    Button(AppL10n.message("pf14d9681be15")) { operation.cancel() }
                } else if roots.isEmpty || report != nil {
                    Button(AppL10n.message("galaxy.retry"), action: connect)
                        .buttonStyle(PhotoReviewButtonStyle(prominent: true))
                } else {
                    Button(AppL10n.message("galaxy.compare"), action: compare)
                        .buttonStyle(PhotoReviewButtonStyle(prominent: true))
                        .disabled(origin == nil || targets.isEmpty).accessibilityIdentifier("galaxy-compare")
                }
            }
        }.padding(20).frame(width: 690, height: 514)
            .background(WorkspaceColor.canvas).foregroundStyle(WorkspaceColor.ink)
            .onAppear(perform: connect)
            .onDisappear {
                operation?.cancel()
                let active = session
                Task { await active.close() }
            }
    }

    private var browser: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button {
                    var parent = trail
                    parent.removeLast()
                    navigate(parent)
                } label: { Image(systemName: "chevron.left") }
                    .disabled(trail.isEmpty).accessibilityLabel(AppL10n.message("galaxy.back"))
                Text(model + (trail.last.map { " / " + $0.path } ?? "")).font(.headline)
                    .lineLimit(1).truncationMode(.middle)
            }
            HStack(spacing: 10) {
                List(visible, id: \.self) { item in
                    HStack {
                        Toggle(isOn: Binding(get: { targets.contains(item) }, set: { selected in
                            if selected { targets.append(item) } else { targets.removeAll { $0 == item } }
                        })) { Text(item.path) }.labelsHidden().toggleStyle(.checkbox)
                            .disabled(targets.contains { $0 != item && ($0.contains(item) || item.contains($0)) })
                        Button { navigate(trail + [item]) } label: {
                            HStack {
                                Image(systemName: item.handles.isEmpty ? "internaldrive" : "folder")
                                    .foregroundStyle(WorkspaceColor.accent)
                                Text(item.path.components(separatedBy: "/").last ?? item.path)
                                    .lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Image(systemName: "chevron.right").foregroundStyle(.secondary)
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain).help(item.path)
                    }
                }.overlay { if visible.isEmpty { Text(AppL10n.message("galaxy.noFolders")).foregroundStyle(.secondary) } }
                VStack(alignment: .leading) {
                    Text(AppL10n.message("galaxy.selected") + " · \(targets.count)").font(.headline)
                    List(targets, id: \.self) { item in
                        HStack {
                            Text(item.path).lineLimit(2).truncationMode(.middle).help(item.path)
                            Spacer()
                            Button { targets.removeAll { $0 == item } } label: { Image(systemName: "xmark.circle") }
                                .buttonStyle(.plain).accessibilityLabel(AppL10n.message("p293182ec397e"))
                        }
                    }
                }.frame(width: 250)
            }
        }
    }

    private func results(_ result: GalaxyReport) -> some View {
        let rows = switch tab {
        case 0: result.missing
        case 1: result.uncertain
        case 2: result.matched
        case 4: result.pending
        default: result.converted
        }
        return VStack(alignment: .leading, spacing: 8) {
            Text(model + " · " + targets.map(\.path).joined(separator: ", ")).lineLimit(1).truncationMode(.middle)
            let categories = Picker("", selection: $tab) {
                Text(AppL10n.message("galaxy.match") + "  \(result.matched.count)").tag(2)
                Text(AppL10n.message("galaxy.converted") + "  \(result.converted.count)").tag(3)
                Text(AppL10n.message("galaxy.pending") + "  \(result.pending.count)").tag(4)
                Text(AppL10n.message("galaxy.missing") + "  \(result.missing.count)").tag(0)
                Text(AppL10n.message("galaxy.unknown") + "  \(result.uncertain.count)").tag(1)
            }.labelsHidden()
            ViewThatFits(in: .horizontal) {
                categories.pickerStyle(.segmented)
                categories.pickerStyle(.segmented).controlSize(.small)
                categories.pickerStyle(.menu)
            }
            if tab == 4 {
                Label(AppL10n.message("galaxy.pendingHint"), systemImage: "clock.badge.exclamationmark")
                    .font(.caption).fixedSize(horizontal: false, vertical: true)
            }
            if !result.unreadable.isEmpty {
                Label(AppL10n.message("galaxy.readError") + " · \(result.unreadable.count)", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(WorkspaceColor.danger)
            }
            List {
                ForEach(rows) { row in
                    VStack(alignment: .leading) {
                        Text(row.source).textSelection(.enabled)
                        if let destination = row.destination {
                            Text(destination).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                    }
                }
                if tab == 1 {
                    ForEach(result.unreadable, id: \.self) { path in
                        Label(path, systemImage: "iphone.gen2").textSelection(.enabled)
                    }
                }
            }
        }
    }

    private func perform(_ work: @escaping @MainActor () async throws -> Void) {
        guard operation == nil else { return }
        error = nil
        progress = ""
        operation = Task { @MainActor in
            defer { operation = nil }
            do {
                try await work()
                try Task.checkCancellation()
            } catch {
                await session.close()
                roots = []; trail = []; visible = []; targets = []; report = nil
                if !Task.isCancelled {
                    self.error = (error as? GalaxyFailure ?? .changed).message
                }
            }
        }
    }

    private func connect() {
        perform {
            report = nil; trail = []; targets = []; visible = []; roots = []
            (model, roots) = try await session.connect()
            visible = roots
        }
    }

    private func navigate(_ path: [GalaxyFolder]) {
        perform {
            if let folder = path.last { visible = try await session.folders(in: folder) }
            else { visible = roots }
            trail = path
        }
    }

    private func compare() {
        guard let origin else { return }
        perform {
            let indicator = $progress
            let result = try await session.compare(origin: origin, targets: targets) { done, total in
                if done % 16 == 0 || done + 1 == total {
                    Task { @MainActor in indicator.wrappedValue = "\(done + 1) / \(total)" }
                }
            }
            try Task.checkCancellation()
            if !result.missing.isEmpty { tab = 0 }
            else if !result.uncertain.isEmpty || !result.unreadable.isEmpty { tab = 1 }
            else if !result.pending.isEmpty { tab = 4 }
            else { tab = result.converted.isEmpty ? 2 : 3 }
            report = result
        }
    }
}
