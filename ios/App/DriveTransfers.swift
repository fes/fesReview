import Foundation

// Use the system service for Drive reads and file-backed writes. OAuth stays
// ephemeral. Scheduled refresh is a separate permission from completing a tap.
@MainActor
final class DriveTransfers: NSObject, @preconcurrency URLSessionDownloadDelegate, @preconcurrency URLSessionDataDelegate {
  static let shared = DriveTransfers()
  @TaskLocal static var scheduled = false
  @TaskLocal static var visiblePoll = false
  static var requested: Bool { !scheduled && !visiblePoll }

  private func permitted(_ library: String) throws {
    try Task.checkCancellation()
    if Self.scheduled && !DeskRefresh.enabled(library) { throw CancellationError() }
  }

  // Never serialize a Drive URL, account, bearer token or upload session in a task name.
  private func transferKey(_ library: String, _ identity: String) -> String {
    prefix(library) + DeskStore.hash(Data(identity.utf8)) + (Self.requested ? ".manual" : "")
  }
  static let identifier = (Bundle.main.bundleIdentifier ?? "fesReview") + ".drive"
  var finishEvents: (() -> Void)?

  private lazy var session: URLSession = {
    let config = URLSessionConfiguration.background(withIdentifier: Self.identifier)
    config.sessionSendsLaunchEvents = true
    config.isDiscretionary = false
    config.timeoutIntervalForResource = 24 * 60 * 60
    config.httpShouldSetCookies = false
    config.urlCredentialStorage = nil
    config.urlCache = nil
    return URLSession(configuration: config, delegate: self, delegateQueue: .main)
  }()

  private final class Pending {
    let result: CheckedContinuation<(URL?, Data, URLResponse), Error>
    var file: URL?
    var bytes = Data()
    init(_ result: CheckedContinuation<(URL?, Data, URLResponse), Error>) { self.result = result }
  }
  private var episodes: [Int: EpisodeReport] = [:]
  private var activeEpisodes = Set<String>()
  private var pending: [Int: Pending] = [:]

  // A completed download can outlive its caller. Quarantine those bytes until
  // the next matching listing and the normal size and SHA checks in fetch().
  private let cache = URL.cachesDirectory.appendingPathComponent("DriveTransfers", isDirectory: true)
  private func prefix(_ library: String) -> String { DeskStore.hash(Data(library.utf8)) + "." }

  func reconnect() {
    _ = session
    for url in (try? FileManager.default.contentsOfDirectory(at: cache, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
      if let date = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
        date.timeIntervalSinceNow < -86400 { try? FileManager.default.removeItem(at: url) }
    }
  }

  func cancel(library: String, uploadsOnly: Bool = false, scheduledOnly: Bool = false) {
    let scope = prefix(library)
    #if !REVIEW_SMOKE
    session.getAllTasks { tasks in
      for task in tasks where task.taskDescription?.hasPrefix(scope) == true
        && (!scheduledOnly || !Self.explicit(task.taskDescription ?? ""))
        && (!uploadsOnly || task is URLSessionUploadTask) { task.cancel() }
    }
    #endif
    if !uploadsOnly {
      for url in (try? FileManager.default.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil)) ?? []
        where url.lastPathComponent.hasPrefix(scope) && (!scheduledOnly || !Self.explicit(url.lastPathComponent)) { try? FileManager.default.removeItem(at: url) }
    }
  }

  nonisolated static func explicit(_ key: String) -> Bool {
    let name = key.hasSuffix(".request") ? String(key.dropLast(8)) : key
    return name.hasSuffix(".episode") || name.hasSuffix(".manual")
  }

  func downloadKey(_ url: URL, library: String, checksum: String) -> String {
    prefix(library) + DeskStore.hash(Data((url.absoluteString + checksum).utf8))
  }

  // A request marker is scoped to one library, Drive file ID and digest.
  // It never authorizes scheduling a refresh or sending a feedback packet.
  func quarantine(_ location: URL, key: String, taskID: Int? = nil) throws {
    let requested = Self.explicit(key)
    let base = requested ? String(key.prefix(129)) : key
    guard !requested || key == base + ".episode" || key == base + ".manual" else { throw CancellationError() }
    guard base.range(of: #"^[a-f0-9]{64}\.[a-f0-9]{64}\z"#, options: .regularExpression) != nil,
      requested || UserDefaults.standard.bool(forKey: "desk.background." + key.prefix(64))
    else { throw CancellationError() }
    if requested {
      let marker = cache.appendingPathComponent(key + ".request")
      guard let taskID, (try? Data(contentsOf: marker)) == Data(String(taskID).utf8)
      else { throw CancellationError() }
      try? FileManager.default.removeItem(at: marker)
    }
    try LocalReviews.ensureDirectory(cache)
    try FileManager.default.moveItem(at: location, to: cache.appendingPathComponent(key))
  }

  private func mediaURL(_ request: URLRequest) throws -> URL {
    guard let url = request.url, url.absoluteString == DeskDrive.api + "/" + url.lastPathComponent + "?alt=media&supportsAllDrives=true",
      DriveLibrary.validID(url.lastPathComponent), request.httpMethod == "GET"
    else { throw ReviewError("Unexpected Drive download.") }
    return url
  }

  // The system deletes the download location when its callback returns. Read
  // status there, without adopting a file or creating an app-owned copy.
  func productionStatus(_ request: URLRequest, library: String) async throws -> (Data, URLResponse) {
    _ = try mediaURL(request)
    try permitted(library)
    #if REVIEW_SMOKE && targetEnvironment(simulator)
    let (file, response) = try await DeskDrive.network.download(for: request)
    defer { try? FileManager.default.removeItem(at: file) }
    try DriveAccessDenied.check(response)
    return (try SystemFile.read(file), response)
    #else
    return try await transientRead(request, library: library)
    #endif
  }

  private func transientRead(_ request: URLRequest, library: String) async throws -> (Data, URLResponse) {
    let key = transferKey(library, UUID().uuidString) + ".transient"
    let (_, bytes, response) = try await run(session.downloadTask(with: request), key: key)
    try DriveAccessDenied.check(response)
    return (bytes, response)
  }

  func download(_ request: URLRequest, library: String, checksum: String, episode: EpisodeDownload? = nil) async throws -> (URL, URLResponse) {
    let url = try mediaURL(request)
    let base = downloadKey(url, library: library, checksum: checksum)
    let key = base + (episode != nil ? ".episode" : Self.requested ? ".manual" : "")
    let cached = cache.appendingPathComponent(key)
    #if !REVIEW_SMOKE || !targetEnvironment(simulator)
    let tasks = await session.allTasks
    #endif
    try permitted(library)
    #if !REVIEW_SMOKE || !targetEnvironment(simulator)
    let existing = tasks.first { $0.taskDescription == key && $0.state == .running }
    if let existing, pending[existing.taskIdentifier] != nil {
      throw ReviewError("This download is already in progress.")
    }
    #endif
    if let episode {
      // The connection may have been revoked during listing or session enumeration.
      try episode.validate()
      guard activeEpisodes.insert(key).inserted else {
        throw ReviewError("This episode is already downloading. Retry shortly.")
      }
    }
    defer { if episode != nil { activeEpisodes.remove(key) } }
    let prior = cache.appendingPathComponent(base)
    let use = Self.explicit(key) && !FileManager.default.fileExists(atPath: cached.path) ? prior : cached
    if FileManager.default.fileExists(atPath: use.path) {
      let temp = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try FileManager.default.moveItem(at: use, to: temp)
      return (temp, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
    #if REVIEW_SMOKE && targetEnvironment(simulator)
    let result = try await DeskDrive.network.download(for: request)
    if let episode { episode.report(.bytes(Int64(try Data(contentsOf: result.0).count))) }
    return result
    #else
    let marker = cache.appendingPathComponent(key + ".request")
    if Self.explicit(key) { try LocalReviews.ensureDirectory(cache) }
    let task = existing ?? session.downloadTask(with: request)
    if Self.explicit(key) {
      do { try Data(String(task.taskIdentifier).utf8).write(to: marker, options: .atomic) }
      catch { task.cancel(); throw error }
      task.priority = URLSessionTask.highPriority
    }
    if let episode {
      episodes[task.taskIdentifier] = episode.report
      episode.report(.bytes(task.countOfBytesReceived))
    }
    defer {
      episodes.removeValue(forKey: task.taskIdentifier)
      if Self.explicit(key) { try? FileManager.default.removeItem(at: marker) }
    }
    let (file, _, response) = try await run(task, key: key)
    try DriveAccessDenied.check(response)
    guard let file else { throw ReviewError("Drive download interrupted. Retry Sync.") }
    return (file, response)
    #endif
  }

  // Listings and version checks must be fresh. Never adopt an orphaned
  // metadata response as authority to send feedback or select a folder.
  func metadata(_ request: URLRequest, library: String, transient: Bool = false) async throws -> (Data, URLResponse) {
    guard let url = request.url, request.httpMethod == "GET", url.scheme == "https",
      url.host == "www.googleapis.com", url.user == nil, url.password == nil, url.port == nil,
      url.fragment == nil, url.path.range(of: #"^/drive/v[23]/files(/[A-Za-z0-9_-]{1,256})?\z"#,
                                          options: .regularExpression) != nil,
      URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains(where: { $0.name == "alt" }) != true
    else { throw ReviewError("Unexpected Drive lookup.") }
    try permitted(library)
    #if REVIEW_SMOKE && targetEnvironment(simulator)
    return try await DeskDrive.network.data(for: request)
    #else
    if transient { return try await transientRead(request, library: library) }
    let key = transferKey(library, UUID().uuidString + url.absoluteString)
    let (file, _, response) = try await run(session.downloadTask(with: request), key: key)
    guard let file else { return (Data(), response) }
    defer { try? FileManager.default.removeItem(at: file) }
    guard let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 16_000_000
    else { throw ReviewError("Drive metadata is too large.") }
    return (try Data(contentsOf: file), response)
    #endif
  }

  // The old exchange creates immutable attachments and events. The newer
  // per-device exchange may only replace an existing file with its exact ETag.
  nonisolated static let createEndpoint =
    "https://www.googleapis.com/upload/drive/v3/files?uploadType=resumable&supportsAllDrives=true&fields=id,name,sha256Checksum"

  nonisolated static func resumable(_ url: URL) -> Bool {
    guard url.absoluteString.hasPrefix("https://www.googleapis.com/upload/drive/v3/files?"),
      url.fragment == nil, let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
    else { return false }
    let ids = query.filter { $0.name == "upload_id" }
    return ids.count == 1 && ids[0].value?.isEmpty == false &&
      query.filter { $0.name == "uploadType" }.map(\.value) == ["resumable"]
  }

  func upload(_ request: URLRequest, file: URL, library: String,
              creating name: String? = nil,
              authorize: @MainActor @Sendable () throws -> Void = {}) async throws -> (Data, URLResponse) {
    guard let url = request.url else { throw ReviewError("Missing Drive destination.") }
    let identity: String
    if let name {
      guard DeskStore.blob(name) || name.range(of: #"^event-[a-zA-Z0-9_-]{1,96}\.json\z"#, options: .regularExpression) != nil,
        (request.httpMethod == "POST" && url.absoluteString == Self.createEndpoint) ||
        (request.httpMethod == "PUT" && Self.resumable(url) && file.lastPathComponent == name)
      else { throw ReviewError("Unexpected Drive creation request.") }
      identity = "create:" + name
    } else {
      guard DriveLibrary.validID(url.lastPathComponent),
        url.absoluteString == "https://www.googleapis.com/upload/drive/v2/files/" + url.lastPathComponent +
          "?uploadType=media&supportsAllDrives=true&fields=id,title,sha256Checksum,parents(id),etag",
        request.httpMethod == "PUT", let tag = request.value(forHTTPHeaderField: "If-Match"), !tag.isEmpty, tag != "*"
      else { throw ReviewError("Unexpected Drive upload.") }
      identity = url.absoluteString
    }
    try permitted(library)
    #if REVIEW_SMOKE && targetEnvironment(simulator)
    try authorize()
    return try await DeskDrive.network.upload(for: request, fromFile: file)
    #else
    let key = transferKey(library, identity)
    let base = prefix(library) + DeskStore.hash(Data(identity.utf8))
    let tasks = await session.allTasks
    guard !tasks.contains(where: { $0.taskDescription == base || $0.taskDescription == base + ".manual" }) else {
      throw ReviewError("A feedback upload is already running. Sync again after it finishes.")
    }
    try permitted(library)
    try authorize()
    let (_, bytes, response) = try await run(session.uploadTask(with: request, fromFile: file), key: key)
    return (bytes, response)
    #endif
  }

  private func run(_ task: URLSessionTask, key: String) async throws -> (URL?, Data, URLResponse) {
    guard pending[task.taskIdentifier] == nil else { throw ReviewError("This transfer is already running.") }
    task.taskDescription = key
    let scheduled = Self.scheduled
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { result in
        pending[task.taskIdentifier] = Pending(result)
        task.resume()
      }
    } onCancel: {
      // Expiration of a scheduled refresh ends the Swift waiter. iOS may
      // finish the file. Disconnect and explicit cancellation still stop it.
      if !scheduled { task.cancel() }
      // The daemon can take time to acknowledge cancellation. Release this
      // waiter once so the retry does not have to wait for that callback.
      Task { @MainActor in
        let id = task.taskIdentifier
        guard let job = self.pending.removeValue(forKey: id) else { return }
        if let file = job.file { try? FileManager.default.removeItem(at: file) }
        try? FileManager.default.removeItem(at: self.cache.appendingPathComponent(key + ".request"))
        job.result.resume(throwing: CancellationError())
      }
    }
  }

  func urlSession(_ session: URLSession, downloadTask task: URLSessionDownloadTask,
                  didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                  totalBytesExpectedToWrite: Int64) {
    episodes[task.taskIdentifier]?(.bytes(totalBytesWritten))
  }

  func urlSession(_ session: URLSession, downloadTask task: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
    guard let response = task.response as? HTTPURLResponse, response.statusCode == 200,
      response.url == task.originalRequest?.url else { return }
    if task.taskDescription?.hasSuffix(".transient") == true {
      guard let job = pending[task.taskIdentifier] else { return }
      do { job.bytes = try SystemFile.read(location) }
      catch { pending.removeValue(forKey: task.taskIdentifier)?.result.resume(throwing: error) }
      return
    }
    if let job = pending[task.taskIdentifier] {
      let temp = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      do {
        try FileManager.default.moveItem(at: location, to: temp)
        job.file = temp
      } catch {
        pending.removeValue(forKey: task.taskIdentifier)?.result.resume(throwing: error)
      }
    } else if let key = task.taskDescription, task.originalRequest?.url?.query == "alt=media&supportsAllDrives=true" {
      try? quarantine(location, key: key, taskID: task.taskIdentifier)
    }
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    guard let job = pending[dataTask.taskIdentifier] else { return }
    guard job.bytes.count + data.count <= 1_048_576 else { dataTask.cancel(); return }
    job.bytes.append(data)
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    // An upload with no waiting caller is reconciled by the next sync. Only a
    // matching receipt can clear the outbox, even after successful HTTP delivery.
    guard let job = pending.removeValue(forKey: task.taskIdentifier) else { return }
    guard error == nil, let response = task.response, response.url == task.originalRequest?.url else {
      if let file = job.file { try? FileManager.default.removeItem(at: file) }
      job.result.resume(throwing: error ?? ReviewError("Unexpected Drive response."))
      return
    }
    job.result.resume(returning: (job.file, job.bytes, response))
  }

  func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
    let completion = finishEvents
    finishEvents = nil
    completion?()
  }
}
