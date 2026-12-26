import Foundation

struct DirectoryBookmarkStore {
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func save(_ directory: URL, for key: String) throws {
        guard directory.isFileURL else { throw DirectoryBookmarkError.notAFileURL }
        let bookmark = try directory.standardizedFileURL.bookmarkData()
        defaults.set(bookmark, forKey: key)
    }

    func savePair(origin: URL, target: URL, originKey: String, targetKey: String, libraryTargetKey: String) throws {
        guard origin.isFileURL, target.isFileURL else { throw DirectoryBookmarkError.notAFileURL }
        // Resolve both bookmarks first so a disconnected volume leaves both previous choices intact.
        let first = try origin.standardizedFileURL.bookmarkData()
        let second = try target.standardizedFileURL.bookmarkData()
        defaults.set(first, forKey: originKey)
        defaults.set(second, forKey: targetKey)
        defaults.set(second, forKey: libraryTargetKey)
    }

    func remove(_ key: String) { defaults.removeObject(forKey: key) }

    func contains(_ key: String) -> Bool {
        defaults.data(forKey: key) != nil
    }

    func resolve(_ key: String) -> URL? {
        guard let bookmark = defaults.data(forKey: key) else { return nil }
        var isStale = false
        do {
            let directory = try URL(
                resolvingBookmarkData: bookmark,
                options: [],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ).standardizedFileURL
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory),
                  isDirectory.boolValue else { return nil }
            if isStale {
                try save(directory, for: key)
            }
            return directory
        } catch {
            // Keep unresolved bookmarks: an external volume may simply be disconnected.
            return nil
        }
    }
}

enum DirectoryBookmarkError: Error {
    case notAFileURL
}

/// Keep all slots together so a removal, reorder or rollback cannot pair a
/// reference with the wrong targets. The old two-slot defaults are read only.
struct ComparisonFolderSelection: Codable {
    struct Folder: Codable {
        let bookmark: Data
        private(set) var lastLocation: URL?
        private var identity: OrganizationRootID?
        private var volume: String?

        init(_ url: URL) throws {
            guard url.isFileURL else { throw DirectoryBookmarkError.notAFileURL }
            let directory = url.standardizedFileURL.resolvingSymlinksInPath()
            identity = try OrganizationRoot(directory).identity
            volume = try? directory.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
            bookmark = try directory.bookmarkData()
            lastLocation = directory
        }

        init(legacy bookmark: Data) { self.bookmark = bookmark }

        mutating func resolve() -> URL? {
            var stale = false
            guard let resolved = try? URL(resolvingBookmarkData: bookmark, options: [.withoutMounting, .withoutUI],
                                          relativeTo: nil, bookmarkDataIsStale: &stale) else { return nil }
            let directory = resolved.standardizedFileURL.resolvingSymlinksInPath()
            guard let actual = try? OrganizationRoot(directory).identity else { return nil }
            let actualVolume = try? directory.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
            if let identity {
                // A same-name folder on a replacement disk isn't the selected target.
                guard identity.inode == actual.inode,
                      volume.map({ $0 == actualVolume }) ?? (identity.device == actual.device) else { return nil }
            }
            if stale, let refreshed = try? Folder(directory) { self = refreshed }
            lastLocation = directory
            identity = actual
            volume = actualVolume
            return directory
        }
    }

    var reference: Folder?
    var targets: [Folder] = []
    var takeout: Folder?
    var libraryTarget: Folder?
}

extension DirectoryBookmarkStore {
    private static let comparisonSelectionKey = "PhotoMaster.personal.comparison.v1"

    func comparisonSelection() throws -> ComparisonFolderSelection {
        if let data = defaults.data(forKey: Self.comparisonSelectionKey) {
            return try PropertyListDecoder().decode(ComparisonFolderSelection.self, from: data)
        }
        func previous(_ key: String) -> ComparisonFolderSelection.Folder? {
            defaults.data(forKey: key).map { .init(legacy: $0) }
        }
        let library = previous("PhotoMaster.libraryComparison.bookmark")
        let first = previous("PhotoMaster.comparison.1.bookmark") ?? library
        return .init(reference: previous("PhotoMaster.comparison.0.bookmark"),
                     targets: first.map { [$0] } ?? [], takeout: previous("PhotoMaster.takeout.bookmark"),
                     libraryTarget: library ?? first)
    }

    func saveComparisonSelection(_ selection: ComparisonFolderSelection) throws {
        let data = try PropertyListEncoder().encode(selection)
        if defaults.data(forKey: Self.comparisonSelectionKey) != data {
            defaults.set(data, forKey: Self.comparisonSelectionKey)
        }
    }
}
