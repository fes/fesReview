#if REVIEW_SMOKE && targetEnvironment(simulator)
    import Foundation

    extension ProjectLibrary {
        // Use only disposable simulator fixtures. The caller relaunches the app
        // between prepare and verify so persistence isn't just an in-memory check.
        static func check(_ stage: String) throws {
            let docs = URL.documentsDirectory
            let fm = FileManager.default
            let zip = docs.appendingPathComponent("Lip.zip")
            let export = docs.appendingPathComponent("Exports/feedback.zip")
            let original = try Source.identify(zip, name: "")
            func require(_ value: Bool, _ message: String) throws {
                if !value { throw ReviewError(message) }
            }
            guard let first = try ProjectArchive.unpackIfPresent(zip) else { throw ReviewError("Missing project.") }
            let note = first.appendingPathComponent("offline-note.txt")
            if stage == "prepare" {
                try "Unsent changes".write(to: note, atomically: true, encoding: .utf8)
                try LocalReviews.ensureDirectory(export.deletingLastPathComponent())
                try Data([1, 2, 3]).write(to: export)
                _ = try ProjectArchive.unpackIfPresent(docs.appendingPathComponent("Other.zip"))
                let list = ProjectLibrary()
                try require(list.active.count == 2 && list.archived.isEmpty, "Missing imports.")
                try require(list.active.allSatisfy { $0.canDelete && !list.label(for: $0).contains(" · ") }, "Wrong labels.")
                setArchived(true, folder: first)
            } else {
                let list = ProjectLibrary()
                try require(list.active.count == 1 && list.archived.map(\.folder) == [first], "Archive lost on relaunch.")
                try require(try String(contentsOf: note, encoding: .utf8) == "Unsent changes", "Reimport lost notes.")
                setArchived(false, folder: first)
                try require(ProjectLibrary().active.count == 2 && ProjectLibrary().archived.isEmpty, "Restore failed.")
                guard let disposable = try ProjectArchive.unpackIfPresent(docs.appendingPathComponent("Duplicate.zip")),
                    let copy = ProjectLibrary().active.first(where: { $0.folder == disposable })
                else { throw ReviewError("Missing duplicate fixture.") }
                let duplicates = ProjectLibrary()
                let siblings = duplicates.active.filter { $0.title == copy.title }
                try require(siblings.count == 2 && Set(siblings.map { duplicates.label(for: $0) }).count == 2, "Ambiguous names.")
                let moved = docs.appendingPathComponent("moved", isDirectory: true)
                try fm.moveItem(at: disposable, to: moved)
                try fm.createSymbolicLink(at: disposable, withDestinationURL: first)
                do {
                    try copy.deleteLocalCopy()
                    throw CocoaError(.fileWriteUnknown)
                } catch is ReviewError {}
                try fm.removeItem(at: disposable)
                try fm.createDirectory(at: disposable, withIntermediateDirectories: false)
                do {
                    try copy.deleteLocalCopy()
                    throw CocoaError(.fileWriteUnknown)
                } catch is ReviewError {}
                try fm.removeItem(at: disposable)
                try fm.moveItem(at: moved, to: disposable)
                try copy.deleteLocalCopy()
                try require(!fm.fileExists(atPath: disposable.path) && ProjectLibrary().active.count == 2, "Wrong removal.")
                try require(try Source.identify(zip, name: "").sha256 == original.sha256, "Original changed.")
                try require(try Data(contentsOf: export) == Data([1, 2, 3]), "Feedback lost.")
                try require(try String(contentsOf: note, encoding: .utf8) == "Unsent changes", "Other project changed.")
            }
        }
    }
#endif
