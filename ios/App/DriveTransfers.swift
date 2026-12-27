import Foundation

// Only fixed Drive media endpoints go to the system transfer service. Sign-in,
// token refresh, discovery and setup still use the ephemeral foreground client.
@MainActor
final class DriveTransfers: NSObject, @preconcurrency URLSessionDownloadDelegate, @preconcurrency URLSessionDataDelegate {
  static let shared = DriveTransfers()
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

  func cancel(library: String, uploadsOnly: Bool = false, keepEpisodes: Bool = false) {
    let scope = prefix(library)
    #if !REVIEW_SMOKE
    session.getAllTasks { tasks in
      for task in tasks where task.taskDescription?.hasPrefix(scope) == true
        && (!keepEpisodes || task.taskDescription?.hasSuffix(".episode") != true)
        && (!uploadsOnly || task is URLSessionUploadTask) { task.cancel() }
    }
    #endif
    if !uploadsOnly {
      for url in (try? FileManager.default.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil)) ?? []
        where url.lastPathComponent.hasPrefix(scope) && (!keepEpisodes || !url.lastPathComponent.contains(".episode")) { try? FileManager.default.removeItem(at: url) }
    }
  }

  func downloadKey(_ url: URL, library: String, checksum: String) -> String {
    prefix(library) + DeskStore.hash(Data((url.absoluteString + checksum).utf8))
  }

  // A request marker is scoped to one library, Drive file ID and digest.
  // It never authorizes scheduling a refresh or sending a feedback packet.
  func quarantine(_ location: URL, key: String, taskID: Int? = nil) throws {
    let episode = key.hasSuffix(".episode")
    let base = episode ? String(key.dropLast(".episode".count)) : key
    guard base.range(of: #"^[a-f0-9]{64}\.[a-f0-9]{64}\z"#, options: .regularExpression) != nil,
      episode || UserDefaults.standard.bool(forKey: "desk.background." + key.prefix(64))
    else { throw CancellationError() }
    if episode {
      let marker = cache.appendingPathComponent(key + ".request")
      guard let taskID, (try? Data(contentsOf: marker)) == Data(String(taskID).utf8)
      else { throw CancellationError() }
      try? FileManager.default.removeItem(at: marker)
    }
    try LocalReviews.ensureDirectory(cache)
    try FileManager.default.moveItem(at: location, to: cache.appendingPathComponent(key))
  }

  func download(_ request: URLRequest, library: String, checksum: String, episode: EpisodeDownload? = nil) async throws -> (URL, URLResponse) {
    guard let url = request.url, url.absoluteString == DeskDrive.api + "/" + url.lastPathComponent + "?alt=media&supportsAllDrives=true",
      DriveLibrary.validID(url.lastPathComponent), request.httpMethod == "GET"
    else { throw ReviewError("Unexpected Drive download.") }
    let base = downloadKey(url, library: library, checksum: checksum)
    let key = base + (episode == nil ? "" : ".episode")
    let cached = cache.appendingPathComponent(key)
    #if !REVIEW_SMOKE || !targetEnvironment(simulator)
    let tasks = await session.allTasks
    #endif
    try Task.checkCancellation()
    guard episode != nil || DeskRefresh.enabled(library) else { throw CancellationError() }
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
    let use = episode != nil && !FileManager.default.fileExists(atPath: cached.path) ? prior : cached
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
    if episode != nil { try LocalReviews.ensureDirectory(cache) }
    let task = existing ?? session.downloadTask(with: request)
    if let episode {
      do { try Data(String(task.taskIdentifier).utf8).write(to: marker, options: .atomic) }
      catch { task.cancel(); throw error }
      task.priority = URLSessionTask.highPriority
      episodes[task.taskIdentifier] = episode.report
      episode.report(.bytes(task.countOfBytesReceived))
    }
    defer {
      episodes.removeValue(forKey: task.taskIdentifier)
      if episode != nil { try? FileManager.default.removeItem(at: marker) }
    }
    let (file, _, response) = try await run(task, key: key)
    guard let file else { throw ReviewError("Drive download interrupted. Retry Sync.") }
    return (file, response)
    #endif
  }

  func upload(_ request: URLRequest, file: URL, library: String) async throws -> (Data, URLResponse) {
    guard let url = request.url, DriveLibrary.validID(url.lastPathComponent),
      url.absoluteString.hasPrefix("https://www.googleapis.com/upload/drive/v2/files/" + url.lastPathComponent + "?uploadType=media&"),
      request.httpMethod == "PUT", let tag = request.value(forHTTPHeaderField: "If-Match"), !tag.isEmpty, tag != "*"
    else { throw ReviewError("Unexpected Drive upload.") }
    try Task.checkCancellation()
    guard DeskRefresh.enabled(library) else { throw CancellationError() }
    #if REVIEW_SMOKE && targetEnvironment(simulator)
    return try await DeskDrive.network.upload(for: request, fromFile: file)
    #else
    let key = prefix(library) + DeskStore.hash(Data(url.absoluteString.utf8))
    let tasks = await session.allTasks
    guard !tasks.contains(where: { $0.taskDescription == key }) else {
      throw ReviewError("A feedback upload is already running. Sync again after it finishes.")
    }
    try Task.checkCancellation()
    guard DeskRefresh.enabled(library) else { throw CancellationError() }
    let (_, bytes, response) = try await run(session.uploadTask(with: request, fromFile: file), key: key)
    return (bytes, response)
    #endif
  }

  private func run(_ task: URLSessionTask, key: String) async throws -> (URL?, Data, URLResponse) {
    guard pending[task.taskIdentifier] == nil else { throw ReviewError("This transfer is already running.") }
    task.taskDescription = key
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { result in
        pending[task.taskIdentifier] = Pending(result)
        task.resume()
      }
    } onCancel: {
      task.cancel()
      // The daemon can take time to acknowledge cancellation. Release this
      // waiter once so the retry does not have to wait for that callback.
      Task { @MainActor in
        let id = task.taskIdentifier
        guard self.episodes[id] != nil, let job = self.pending.removeValue(forKey: id) else { return }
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
    if let job = pending[task.taskIdentifier] {
      let temp = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      do {
        try FileManager.default.moveItem(at: location, to: temp)
        job.file = temp
      } catch {
        pending.removeValue(forKey: task.taskIdentifier)?.result.resume(throwing: error)
      }
    } else if let key = task.taskDescription {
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
