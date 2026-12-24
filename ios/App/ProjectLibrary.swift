import Foundation

// Archiving is a library preference. Keep the folder in Projects so importing
// the same ZIP can still find the working copy, including its unsent feedback.
struct ProjectLibrary {
    static private let archiveKey = "archivedProjectFolders"
    let active: [Project]
    let archived: [Project]
    var isEmpty: Bool { active.isEmpty && archived.isEmpty }

    struct Project: Identifiable, Sendable {
        let folder: URL
        let title: String
        fileprivate let fileNumber: UInt64
        fileprivate let imported: Bool
        var id: String { folder.lastPathComponent }
        var canDelete: Bool { imported && fileNumber != 0 }

        fileprivate init(_ folder: URL) {
            self.folder = folder
            let name = folder.lastPathComponent
            // Only strip the exact suffix written by ProjectArchive.
            let suffix = name.suffix(16)
            imported = name.count > 19 && name.dropLast(16).hasSuffix(" · ")
                && suffix.allSatisfy { "0123456789abcdef".contains($0) }
            title = imported ? String(name.dropLast(19)) : name
            fileNumber = Self.number(folder) ?? 0
        }

        private static func number(_ url: URL) -> UInt64? {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                attrs[.type] as? FileAttributeType == .typeDirectory else { return nil }
            return (attrs[.systemFileNumber] as? NSNumber)?.uint64Value
        }

        // Revalidate the actual directory at confirmation time. Files may have
        // moved or replaced it while the alert was visible.
        func deleteLocalCopy() throws {
            let changed = ReviewError("This project moved or changed. Check the library and try again.")
            let root = ProjectArchive.library
            guard canDelete, folder.deletingLastPathComponent().standardizedFileURL.path == root.standardizedFileURL.path,
                Self.number(root) != nil else { throw changed }
            var coordinationError: NSError?
            var result: Result<Void, Error>?
            NSFileCoordinator().coordinate(writingItemAt: folder, options: .forDeleting, error: &coordinationError) { target in
                result = Result {
                    guard target.standardizedFileURL.path == folder.standardizedFileURL.path,
                        Self.number(root) != nil, Self.number(target) == fileNumber else { throw changed }
                    try Task.checkCancellation()
                    try FileManager.default.removeItem(at: target)
                }
            }
            if let coordinationError { throw coordinationError }
            guard let result else { throw changed }
            try result.get()
        }
    }

    init() {
        let hidden = Set(UserDefaults.standard.stringArray(forKey: Self.archiveKey) ?? [])
        let projects = ProjectArchive.folders().map(Project.init)
        active = projects.filter { !hidden.contains($0.id) }
        archived = projects.filter { hidden.contains($0.id) }
    }

    func label(for project: Project) -> String {
        // Only distinguish identically named imports, including archived copies.
        if project.imported && (active + archived).contains(where: {
            $0.id != project.id && $0.title.localizedCaseInsensitiveCompare(project.title) == .orderedSame
        }) {
            return project.title + " · " + project.id.suffix(6)
        }
        return project.title
    }

    static func setArchived(_ hidden: Bool, folder: URL) {
        guard folder.deletingLastPathComponent().standardizedFileURL.path == ProjectArchive.library.standardizedFileURL.path
        else { return }
        let defaults = UserDefaults.standard
        var names = Set(defaults.stringArray(forKey: archiveKey) ?? [])
        if hidden { names.insert(folder.lastPathComponent) }
        else if names.remove(folder.lastPathComponent) == nil { return }
        defaults.set(Array(names), forKey: archiveKey)
    }
}
