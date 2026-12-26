import Foundation
import UniformTypeIdentifiers

enum IdeaFailure: String, LocalizedError {
  case invalid = "Choose a note or a supported file and try again."
  case storage = "The shared inbox is unavailable. Open the app and import from Files."
  case missing = "An attachment is missing. Check your saved copy."
  case stale = "This reply belongs to another idea or an earlier request. Your draft is unchanged."
  case locked = "Reopen the idea before editing it."
  var errorDescription: String? { rawValue }
}

struct Capture: Codable, Identifiable, Equatable {
  let id: UUID
  let name: String
  let note: String
  let origin: String
  let created: Date
  let file: String?
  static let types = Set(["mp4","m4v","mov","m4a","aac","mp3","wav","aif","aiff","caf","flac",
    "jpg","jpeg","png","heic","heif","gif","webp","tiff","pdf","txt","md","zip","fesrev","otio"])
  var canReview: Bool {
    guard let file else { return false }
    return ["mp4","mov","m4v","zip","fesrev","otio"].contains((file as NSString).pathExtension)
  }
  func url(in root: URL) -> URL? {
    guard let file, Self.types.contains((file as NSString).pathExtension),
      file == id.uuidString + "." + (file as NSString).pathExtension else { return nil }
    return root.appendingPathComponent(file)
  }
}

// Commit a whole share at once. The extension never writes the app's idea index.
// Providers complete on queues chosen by the host. Serialize changes through the lock.
final class CaptureBatch: @unchecked Sendable {
  private let lock = NSLock()
  static var incoming: URL? {
    FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.com.feslabs.fesReview.ios")?.appendingPathComponent("Incoming", isDirectory: true)
  }
  let folder: URL
  private let base: URL
  private let origin: String
  private var items: [Capture] = []
  private let fm = FileManager.default

  init(_ base: URL, origin: String) throws {
    self.base = base
    self.origin = origin
    folder = base.appendingPathComponent(".stage-" + UUID().uuidString)
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
  }
  deinit { try? fm.removeItem(at: folder) }

  func add(_ url: URL? = nil, note: String = "", name: String? = nil, ext: String? = nil) throws {
    lock.lock()
    defer { lock.unlock() }
    let id = UUID()
    let message = note.trimmingCharacters(in: .whitespacesAndNewlines)
    guard message.utf8.count <= 32_768, items.count < 20 else { throw IdeaFailure.invalid }
    var file: String?
    if let url {
      let suffix = (ext ?? url.pathExtension).lowercased()
      guard url.isFileURL, Capture.types.contains(suffix) else { throw IdeaFailure.invalid }
      let values = try url.resourceValues(forKeys: [.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
      guard values.isRegularFile == true, values.isSymbolicLink != true, (values.fileSize ?? 0) > 0
      else { throw IdeaFailure.invalid }
      let path = id.uuidString + "." + suffix
      try fm.copyItem(at: url, to: folder.appendingPathComponent(path))
      file = path
    } else if message.isEmpty { throw IdeaFailure.invalid }
    let heading = name ?? url?.lastPathComponent ?? String(message.prefix(80))
    items.append(Capture(id: id, name: String(heading.prefix(250)), note: message, origin: origin,
                         created: Date(), file: file))
  }

  func commit() throws {
    lock.lock()
    defer { lock.unlock() }
    guard !items.isEmpty else { throw IdeaFailure.invalid }
    try JSONEncoder().encode(items).write(to: folder.appendingPathComponent("capture.json"), options: .atomic)
    try fm.moveItem(at: folder, to: base.appendingPathComponent(UUID().uuidString))
  }
}

extension CaptureBatch {
  static func copy(_ provider: NSItemProvider, into batch: CaptureBatch, note: String) async throws {
    let types = provider.registeredTypeIdentifiers.compactMap { UTType($0) }
    if let type = types.first(where: { type in
      !type.conforms(to: .url) && (type.conforms(to: .image) || type.conforms(to: .movie)
        || type.conforms(to: .audio) || type.conforms(to: .pdf) || type.conforms(to: .archive)
        || ["fesrev","otio"].contains(type.preferredFilenameExtension ?? ""))
    }) ?? types.first(where: { $0 == .fileURL }) ?? (types.contains(.data) && !types.contains(where: { $0.conforms(to: .text) || $0.conforms(to: .url) }) ? .data : nil) {
      return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void,Error>) in
        let suggested = provider.suggestedName
        provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, error in
          do {
            guard let url else { throw error ?? IdeaFailure.invalid }
            let name = suggested ?? url.lastPathComponent
            let suffix = [(name as NSString).pathExtension, url.pathExtension, type.preferredFilenameExtension ?? ""]
              .map { $0.lowercased() }.first { Capture.types.contains($0) }
            try batch.add(url, note: note, name: name, ext: suffix)
            continuation.resume()
          } catch { continuation.resume(throwing: error) }
        }
      }
    }
    let text: String = try await withCheckedThrowingContinuation { continuation in
      if provider.canLoadObject(ofClass: NSURL.self) {
        provider.loadObject(ofClass: NSURL.self) { value, error in
          guard let url = value as? URL, ["http","https"].contains(url.scheme?.lowercased())
          else { continuation.resume(throwing: error ?? IdeaFailure.invalid); return }
          continuation.resume(returning: url.absoluteString)
        }
      } else {
        provider.loadObject(ofClass: NSString.self) { value, error in
          guard let string = value as? String, !string.isEmpty
          else { continuation.resume(throwing: error ?? IdeaFailure.invalid); return }
          continuation.resume(returning: string)
        }
      }
    }
    try batch.add(note: [text,note].filter { !$0.isEmpty }.joined(separator: "\n"))
  }
}
