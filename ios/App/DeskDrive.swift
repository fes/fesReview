import AuthenticationServices
import CryptoKit
import Foundation
import Security
import SwiftUI

// One explicitly linked folder. Credentials and folder bindings never enter a manifest.
enum DeskCredential {
  private static func query(_ id: String) -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "review.exchange",
      kSecAttrAccount as String: id,
    ]
  }
  static func read(_ id: String) -> Data? {
    var q = query(id)
    q[kSecReturnData as String] = true
    var data: CFTypeRef?
    guard SecItemCopyMatching(q as CFDictionary, &data) == errSecSuccess else { return nil }
    return data as? Data
  }
  static func save(_ id: String, _ value: Data) throws {
    let q = query(id)
    let changes = [
      kSecValueData as String: value as Any,
      kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
    ]
    let status = SecItemUpdate(q as CFDictionary, changes as CFDictionary)
    if status == errSecItemNotFound {
      guard SecItemAdd(q.merging(changes) { _, v in v } as CFDictionary, nil) == errSecSuccess
      else { throw ReviewError("Couldn’t store private access.") }
    } else if status != errSecSuccess {
      throw ReviewError("Keychain unavailable.")
    }
  }
  static func clear(_ id: String) { SecItemDelete(query(id) as CFDictionary) }
}

@MainActor
final class DriveLogin: NSObject, ASWebAuthenticationPresentationContextProviding {
  private var session: ASWebAuthenticationSession?
  func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
    UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
      ?? ASPresentationAnchor()
  }
  static func url64(_ data: Data) -> String {
    data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(
      of: "/", with: "_"
    ).replacingOccurrences(of: "=", with: "")
  }
  static var configured: Bool {
    guard let client = Bundle.main.object(forInfoDictionaryKey: "ReviewDriveClient") as? String,
      client.hasSuffix(".apps.googleusercontent.com"),
      let types = Bundle.main.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]]
    else { return false }
    let scheme = client.split(separator: ".").reversed().joined(separator: ".")
    return types.contains { ($0["CFBundleURLSchemes"] as? [String])?.contains(scheme) == true }
  }
  enum Grant: String {
    case project = "drive.file", read = "drive.readonly", sync = "drive"
    var scope: String { "https://www.googleapis.com/auth/" + rawValue }
  }
  func signIn(_ folder: String, grant: Grant = .project) async throws -> DeskDrive {
    guard Self.configured, DriveLibrary.validID(folder),
      let client = Bundle.main.object(forInfoDictionaryKey: "ReviewDriveClient") as? String,
      client.hasSuffix(".apps.googleusercontent.com")
    else {
      throw ReviewError(
        "This installation needs an iOS Drive client and an authorized review folder ID. You can still connect a folder in Files."
      )
    }
    let scheme = client.split(separator: ".").reversed().joined(separator: ".")
    let redirect = scheme + ":/oauth2redirect"
    let state = UUID().uuidString
    let verifier = Self.url64(Data((0..<48).map { _ in UInt8.random(in: 0...255) }))
    let challenge = Self.url64(Data(SHA256.hash(data: Data(verifier.utf8))))
    var url = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
    url.queryItems = [
      "client_id": client, "redirect_uri": redirect, "response_type": "code", "state": state,
      "scope": grant.scope, "prompt": "select_account consent",
      "code_challenge": challenge, "code_challenge_method": "S256",
    ].map(URLQueryItem.init)
    let result: URL = try await withCheckedThrowingContinuation { continuation in
      let auth = ASWebAuthenticationSession(url: url.url!, callbackURLScheme: scheme) {
        response, _ in
        if let response {
          continuation.resume(returning: response)
        } else {
          continuation.resume(throwing: ReviewError("Sign-in cancelled."))
        }
      }
      auth.presentationContextProvider = self
      session = auth
      if !auth.start() { continuation.resume(throwing: ReviewError("Cannot start sign-in.")) }
    }
    let params = URLComponents(url: result, resolvingAgainstBaseURL: false)?.queryItems ?? []
    guard result.scheme == scheme, result.path == "/oauth2redirect",
      params.first(where: { $0.name == "state" })?.value == state,
      let code = params.first(where: { $0.name == "code" })?.value
    else { throw ReviewError("Drive did not authorize this session.") }
    let answer = try await DeskDrive.token([
      "grant_type": "authorization_code", "client_id": client,
      "redirect_uri": redirect, "code": code, "code_verifier": verifier,
    ])
    guard let refresh = answer["refresh_token"] as? String, !refresh.isEmpty,
      (answer["scope"] as? String)?.split(separator: " ").contains(Substring(grant.scope)) == true else {
      throw ReviewError("Reconnect to allow offline review.")
    }
    return DeskDrive(client: client, folder: folder, refresh: refresh)
  }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
  ) { completionHandler(nil) }
}

struct EpisodeDownload: Sendable {
  let report: EpisodeReport
  let validate: @MainActor @Sendable () throws -> Void
}

struct DeskDrive: Codable {
  let client, folder, refresh: String
  #if REVIEW_SMOKE && targetEnvironment(simulator)
  static let network = SyntheticDrive()
  #else
  static let network = URLSession(
    configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)
  #endif
  static let api = "https://www.googleapis.com/drive/v3/files"
  @MainActor static func token(_ values: [String: String]) async throws -> OTObject {
    var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
    request.httpMethod = "POST"
    request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    var body = URLComponents()
    body.queryItems = values.map(URLQueryItem.init)
    request.httpBody = body.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B").data(
      using: .utf8)
    // OAuth credentials must never be serialized into a staged upload.
    let transfer = BackgroundTransfer.hold("Authorize Drive transfer")
    defer { transfer.finish() }
    let (data, response) = try await network.data(for: request)
    try DriveAccessDenied.check(response, oauth: true)
    guard (response as? HTTPURLResponse)?.statusCode == 200,
      let result = try JSONSerialization.jsonObject(with: data) as? OTObject
    else { throw ReviewError("Drive access expired. Sign in again.") }
    return result
  }
  struct File: Decodable {
    let name, id: String
    let sha256Checksum: String?
    let size: String?
    var parents: [String]?
    var modifiedTime: String?
    var mimeType: String?
    var trashed: Bool?
  }
  struct Page: Decodable {
    let nextPageToken: String?
    let files: [File]
    var incompleteSearch: Bool?
  }
  struct Session {
    let access: String
    let folder: String
    func request(_ url: URL) throws -> URLRequest {
      guard url.scheme == "https", url.host == "www.googleapis.com", url.user == nil,
        url.port == nil
      else {
        throw ReviewError("Unexpected transfer destination.")
      }
      var r = URLRequest(url: url)
      r.setValue("Bearer " + access, forHTTPHeaderField: "Authorization")
      return r
    }
    // Before the first index is verified, scope only to the selected folder.
    var setupScope: String { "setup:" + folder }
    func list(native: Bool = false, episodeName: String? = nil, library: String? = nil) async throws -> [String: File] {
      guard DriveLibrary.validID(folder) else { throw ReviewError("Invalid Drive folder.") }
      var query = "'\(folder)' in parents and trashed = false"
      if let episodeName {
        guard DriveLibrary.reviewName(episodeName), !DriveLibrary.feedbackName(episodeName) else {
          throw ReviewError("Invalid episode file.")
        }
        query += " and name = '\(episodeName)'"
      }
      var cursor: String?
      var items = [String: File]()
      repeat {
        var parts = URLComponents(string: DeskDrive.api)!
        parts.queryItems = [
          "q": query,
          "fields": "nextPageToken,incompleteSearch,files(id,name,size,sha256Checksum,parents,mimeType,trashed)", "pageSize": "1000",
          "supportsAllDrives": "true", "includeItemsFromAllDrives": "true",
        ].map(URLQueryItem.init)
        if let cursor { parts.queryItems?.append(URLQueryItem(name: "pageToken", value: cursor)) }
        let (data, response) = try await DriveTransfers.shared.metadata(request(parts.url!), library: library ?? setupScope)
        try DriveAccessDenied.check(response)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
          throw ReviewError("Drive folder not accessible.")
        }
        let page = try JSONDecoder().decode(Page.self, from: data)
        guard page.incompleteSearch != true, cursor == nil || cursor != page.nextPageToken else {
          throw ReviewError("Incomplete Drive listing. Retry Sync.")
        }
        for f in page.files
        where (episodeName == nil || f.name == episodeName) && ((native && DriveLibrary.reviewName(f.name)) || f.name == "production.json" || DeskStore.blob(f.name)
          || f.name.range(
            of: #"^(event|receipt)-[A-Za-z0-9_-]{1,96}\.json\z"#, options: .regularExpression)
            != nil)
        {
          guard DriveLibrary.validID(f.id), items[f.name] == nil,
            !native || (f.parents == [folder] && f.trashed == false && f.mimeType?.hasPrefix("application/vnd.google-apps.") == false)
          else {
            throw ReviewError("Duplicate or invalid Drive entry. Check the exchange folder.")
          }
          items[f.name] = f
        }
        cursor = page.nextPageToken
      } while cursor != nil
      return items
    }
    func fetch(_ f: File, to root: URL, library: String? = nil, episode: EpisodeDownload? = nil) async throws {
      guard DriveLibrary.validID(f.id), let sha = f.sha256Checksum, DeskStore.blob(sha + ".wav"),
        !DeskStore.blob(f.name) || f.name.hasPrefix(sha + ".")
      else { throw ReviewError("Drive hasn’t verified the current file. Retry Sync.") }
      let target = root.appendingPathComponent(f.name)
      // Only the app-created exchange's disposable mirror may refresh repaired
      // feedback. The local outbox still requires byte-for-byte identity.
      let mirror = DeskStore.base.appendingPathComponent(".remote-" + folder, isDirectory: true)
      let replaceable = f.name == "production.json" || (root == mirror &&
        f.name.range(of: #"^(event|receipt)-[A-Za-z0-9_-]{1,96}\.json\z"#, options: .regularExpression) != nil)
      if FileManager.default.fileExists(atPath: target.path) {
        if try Source.identify(Review.regularFile(target), name: f.name).sha256 == f.sha256Checksum
        {
          return
        }
        guard replaceable else {
          throw ReviewError("A published Drive file changed.")
        }
      }
      guard let size = UInt64(f.size ?? ""),
        size > 0, size <= (DeskStore.blob(f.name) ? 16_000_000_000 : DriveLibrary.reviewName(f.name) ? 512_000_000 : 16_000_000)
      else {
        throw ReviewError("Unexpected Drive file size.")
      }
      let url = URL(string: DeskDrive.api + "/" + f.id + "?alt=media&supportsAllDrives=true")!
      if let episode { await episode.report(.download(Int64(size))) }
      let (tmp, res) = try await DriveTransfers.shared.download(request(url), library: library ?? setupScope,
                                                               checksum: sha, episode: episode)
      defer { try? FileManager.default.removeItem(at: tmp) }
      try Task.checkCancellation()
      if let episode { await episode.report(.checking) }
      guard (res as? HTTPURLResponse)?.statusCode == 200,
        let info = try? Source.identify(tmp, name: f.name), info.sha256 == sha, info.size_bytes == size
      else { throw ReviewError("Drive download failed verification.") }
      if replaceable {
        try DeskStore.bytes(tmp).write(to: target, options: .atomic)
      } else {
        try FileManager.default.moveItem(at: tmp, to: target)
      }
    }
    // A completed PUT can outlive its caller and race a stale listing.
    // Reserve one Drive ID per immutable destination before opening a session.
    private func creationID(_ name: String, sha: String, library: String) async throws -> String {
      struct Reservation: Codable { let id, checksum: String }
      struct Generated: Decodable { let ids: [String] }
      let dir = DeskStore.base.appendingPathComponent(".creation-keys", isDirectory: true)
      try LocalReviews.ensureDirectory(dir)
      let key = DeskStore.hash(try JSONEncoder().encode([library, folder, name]))
      let path = dir.appendingPathComponent(key)
      if !FileManager.default.fileExists(atPath: path.path) {
        let endpoint = URL(string: DeskDrive.api + "/generateIds?count=1&space=drive&type=files")!
        let (data, response) = try await DriveTransfers.shared.metadata(request(endpoint), library: library)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
          let ids = try? JSONDecoder().decode(Generated.self, from: data).ids,
          ids.count == 1, DriveLibrary.validID(ids[0]) else { throw ReviewError("Unable to reserve a Drive file.") }
        try DeskStore.immutable(JSONEncoder().encode(Reservation(id: ids[0], checksum: sha)), path)
      }
      let saved = try JSONDecoder().decode(Reservation.self, from: DeskStore.bytes(path))
      guard saved.checksum == sha, DriveLibrary.validID(saved.id) else {
        throw ReviewError("Feedback changed since upload began. Check the saved copy.")
      }
      return saved.id
    }
    func send(_ file: URL, known: [String: File], library: String) async throws {
      let name = file.lastPathComponent
      guard DeskStore.blob(name) || name.range(of: #"^event-[A-Za-z0-9][A-Za-z0-9_-]{0,95}\.json\z"#, options: .regularExpression) != nil
      else { throw ReviewError("Unexpected feedback file.") }
      let info = try Source.identify(Review.regularFile(file), name: name)
      if let remote = known[name] {
        guard remote.sha256Checksum == info.sha256 else {
          throw ReviewError("Different feedback already exists. Both copies were kept.")
        }
        return
      }
      let reserved = try await creationID(name, sha: info.sha256, library: library)
      var initReq = try request(URL(string: DriveTransfers.createEndpoint)!)
      initReq.httpMethod = "POST"
      initReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
      initReq.setValue(String(info.size_bytes), forHTTPHeaderField: "X-Upload-Content-Length")
      let metadata = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: metadata) }
      try JSONSerialization.data(withJSONObject: ["id": reserved, "name": name, "parents": [folder]] as OTObject)
        .write(to: metadata, options: [.withoutOverwriting, .completeFileProtectionUntilFirstUserAuthentication])
      let (_, res) = try await DriveTransfers.shared.upload(initReq, file: metadata, library: library, creating: name)
      if (res as? HTTPURLResponse)?.statusCode == 409 {
        throw ReviewError("Upload may already be complete. Sync again to verify the saved copy.")
      }
      guard let http = res as? HTTPURLResponse, http.statusCode == 200,
        let raw = http.value(forHTTPHeaderField: "Location"), let url = URL(string: raw),
        DriveTransfers.resumable(url)
      else { throw ReviewError("Drive refused the upload.") }
      var req = try request(url)
      req.httpMethod = "PUT"
      let (data, done) = try await DriveTransfers.shared.upload(req, file: file, library: library, creating: name)
      guard let code = (done as? HTTPURLResponse)?.statusCode, (200...201).contains(code),
        let f = try? JSONDecoder().decode(File.self, from: data), f.id == reserved, f.name == name,
        f.sha256Checksum == info.sha256
      else {
        throw ReviewError("Upload unconfirmed. The next sync will check Drive before retrying.")
      }
    }
  }
  func sync(expected: String?, request: String?) async throws -> DeskManifest {
    let response = try await Self.token([
      "grant_type": "refresh_token", "client_id": client, "refresh_token": refresh,
    ])
    guard let access = response["access_token"] as? String, DeskStore.valid(folder) else {
      throw ReviewError("Sign in again.")
    }
    let session = Session(access: access, folder: folder)
    let remote = try await session.list(library: expected)
    guard let manifest = remote["production.json"] else {
      throw ReviewError("No accessible production index in this Drive folder.")
    }
    let mirror = DeskStore.base.appendingPathComponent(".remote-" + folder, isDirectory: true)
    try LocalReviews.ensureDirectory(mirror)
    try await session.fetch(manifest, to: mirror, library: expected)
    let doc = try DeskStore.manifest(DeskStore.bytes(mirror.appendingPathComponent(manifest.name)))
    guard expected == nil || doc.id == expected else { throw ReviewError("Unexpected production.") }
    if expected == nil, UserDefaults.standard.data(forKey: "folder." + doc.id) != nil {
      throw ReviewError("This library already has a Files connection. Use a distinct library ID.")
    }
    if let previous = DeskCredential.read(doc.id),
      try JSONDecoder().decode(Self.self, from: previous).folder != folder
    {
      throw ReviewError("Reconnect the original Drive folder.")
    }
    let root = DeskStore.base.appendingPathComponent(doc.id, isDirectory: true)
    var blobs = Set(doc.items.first(where: { $0.id == request })?.media.map(\.file) ?? [])
    for (name, f) in remote where name.hasPrefix("event-") || name.hasPrefix("receipt-") {
      try await session.fetch(f, to: mirror, library: doc.id)
      if name.hasPrefix("event-") {
        guard let e = try DeskStore.indexedEvent(DeskStore.bytes(mirror.appendingPathComponent(name)), name: name, doc: doc) else { continue }
        blobs.formUnion(e.attachments)
      }
    }
    for name in blobs {
      guard let f = remote[name] else { throw ReviewError("Waiting for a Drive attachment.") }
      try await session.fetch(f, to: mirror, library: doc.id)
    }
    _ = try DeskStore.refresh(mirror, local: root, expected: doc.id, request: request)
    var sent = Set<String>()
    for e in try DeskStore.events(root, doc) where e.author == ProductionDesk.author {
      if DeskStore.received(e.id, in: root) { continue }
      for name in e.attachments + ["event-\(e.id).json"] where sent.insert(name).inserted {
        try Task.checkCancellation()
        try await session.send(root.appendingPathComponent(name), known: remote, library: doc.id)
      }
    }
    return doc
  }
}

// Existing desktop-synchronized libraries use signed per-device files. Keep
// their connection separate from the original app-created exchange protocol.
struct DriveLibrary: Codable {
  let drive: DeskDrive
  let writable: Bool
  var replyID: String?
  var replyName: String?
  var replySlot: String?
  static func key(_ id: String) -> String { "nativeDrive/" + id }
  static func active(_ id: String) -> Bool { UserDefaults.standard.bool(forKey: key(id)) }
  static func load(_ id: String) throws -> Self {
    #if REVIEW_SMOKE && targetEnvironment(simulator)
    let saved = UserDefaults.standard.data(forKey: "fixture." + key(id))
    #else
    let saved = active(id) ? DeskCredential.read(key(id)) : nil
    #endif
    guard active(id), let data = saved,
      let binding = try? JSONDecoder().decode(Self.self, from: data),
      validID(binding.drive.folder), binding.drive.client == Bundle.main.object(forInfoDictionaryKey: "ReviewDriveClient") as? String
    else { throw ReviewError("Google Drive needs sign-in. Open Connection and reconnect the same folder.") }
    return binding
  }
  func initialLink(_ id: String) throws -> FeedbackLink {
    guard writable, replyID != nil, let replyName, Self.feedbackName(replyName),
      let replySlot, UUID(uuidString: replySlot) != nil else { throw ReviewError("Select your dedicated feedback file.") }
    let key = try FeedbackLink.key(id).publicKey.derRepresentation
    let code = String(DeskStore.hash(key).prefix(20)).uppercased()
    return FeedbackLink(bookmark: Data(), slot: replySlot, code: code, direct: true)
  }
  func save(_ id: String, enrolling: Bool = false) throws {
    // Only explicit selection may enable sending. A crash before the first
    // confirmed PUT must leave the same slot resumable, with no delivered IDs.
    let initial: Data?
    if enrolling, try FeedbackLink.stored(id) == nil {
      initial = try JSONEncoder().encode(initialLink(id))
    } else { initial = nil }
    #if REVIEW_SMOKE && targetEnvironment(simulator)
    // Ad-hoc simulator bundles have no Keychain entitlement. Only synthetic
    // Drive sessions may use the disposable test container.
    guard drive.refresh == "test" else { throw ReviewError("Synthetic Drive required.") }
    UserDefaults.standard.set(try JSONEncoder().encode(self), forKey: "fixture." + Self.key(id))
    #else
    try DeskCredential.save(Self.key(id), JSONEncoder().encode(self))
    #endif
    if let initial { UserDefaults.standard.set(initial, forKey: "send." + id) }
    UserDefaults.standard.set(true, forKey: Self.key(id))
  }
  static func forget(_ id: String) {
    #if REVIEW_SMOKE && targetEnvironment(simulator)
    UserDefaults.standard.removeObject(forKey: "fixture." + key(id))
    #else
    DeskCredential.clear(key(id))
    #endif
    UserDefaults.standard.removeObject(forKey: key(id))
  }
  static func validID(_ value: String) -> Bool {
    value.range(of: #"^[A-Za-z0-9_-]{1,256}\z"#, options: .regularExpression) != nil
  }
  static func feedbackName(_ value: String) -> Bool {
    value.range(of: #"^[A-Za-z0-9_-]{1,96}-feedback\.json\z"#, options: .regularExpression) != nil
  }
  static func reviewName(_ value: String) -> Bool {
    feedbackName(value) ||
      value.range(of: #"^(Listen-[A-F0-9]{12}\.wav|Takes-[A-F0-9]{12}\.zip)\z"#, options: .regularExpression) != nil
  }
  struct Choice: Identifiable {
    let id, name, updated: String
  }
  func session() async throws -> DeskDrive.Session {
    try await DriveAccess.shared.session(drive)
  }
  func discover() async throws -> [Choice] {
    let api = try await session()
    var result = [Choice](), seen = Set<String>(), cursor: String?
    repeat {
      var url = URLComponents(string: DeskDrive.api)!
      url.queryItems = ["q": "name = 'production.json' and trashed = false",
        "fields": "nextPageToken,incompleteSearch,files(id,name,parents,modifiedTime,mimeType)",
        "orderBy": "modifiedTime desc", "pageSize": "100", "spaces": "drive",
        "supportsAllDrives": "true", "includeItemsFromAllDrives": "true"].map(URLQueryItem.init)
      if let cursor { url.queryItems?.append(URLQueryItem(name: "pageToken", value: cursor)) }
      let (data, response) = try await DriveTransfers.shared.metadata(api.request(url.url!), library: api.setupScope)
      guard (response as? HTTPURLResponse)?.statusCode == 200 else {
        throw ReviewError("Google couldn’t list review libraries. Check the account and Drive API access.")
      }
      let page = try JSONDecoder().decode(DeskDrive.Page.self, from: data)
      guard page.incompleteSearch != true, cursor == nil || cursor != page.nextPageToken else {
        throw ReviewError("Drive search was incomplete. Retry sign-in.")
      }
      for file in page.files where file.name == "production.json" {
        guard let parent = file.parents?.first, Self.validID(parent), seen.insert(parent).inserted else { continue }
        let meta = URL(string: DeskDrive.api + "/" + parent + "?fields=id,name,trashed,mimeType&supportsAllDrives=true")!
        let (bytes, reply) = try await DriveTransfers.shared.metadata(api.request(meta), library: api.setupScope)
        guard (reply as? HTTPURLResponse)?.statusCode == 200,
          let folder = try? JSONDecoder().decode(DeskDrive.File.self, from: bytes), folder.id == parent,
          folder.trashed == false, folder.mimeType == "application/vnd.google-apps.folder" else { continue }
        result.append(Choice(id: parent, name: folder.name, updated: String((file.modifiedTime ?? "").prefix(10))))
      }
      cursor = page.nextPageToken
    } while cursor != nil
    return result
  }
  func choosing(_ id: String) -> Self {
    Self(drive: DeskDrive(client: drive.client, folder: id, refresh: drive.refresh), writable: writable)
  }
  func audio(_ offer: AudioDeskOffer, root: URL,
             current: @escaping @MainActor @Sendable () -> Bool = { true },
             report: @escaping EpisodeReport = { _ in }) async throws {
    let episode = EpisodeDownload(report: report) {
      guard current() else { throw ReviewError("The assignment changed. Reopen this episode.") }
      #if !REVIEW_SMOKE || !targetEnvironment(simulator)
      let saved = try Self.load(root.lastPathComponent)
      guard saved.drive.folder == drive.folder, saved.drive.refresh == drive.refresh else {
        throw ReviewError("The Drive connection changed. Reopen this episode.")
      }
      #endif
    }
    try await episode.validate()
    await report(.finding)
    let api = try await session()
    try Task.checkCancellation()
    let listing = try await api.list(native: true, episodeName: offer.filename, library: root.lastPathComponent)
    guard let file = listing[offer.filename], file.sha256Checksum == offer.sha256 else {
      throw ReviewError("This recording isn’t current in Drive. Tap Sync and reopen the episode.")
    }
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try LocalReviews.ensureDirectory(dir)
    defer { try? FileManager.default.removeItem(at: dir) }
    try Task.checkCancellation()
    try await api.fetch(file, to: dir, library: root.lastPathComponent, episode: episode)
    try Task.checkCancellation()
    try await episode.validate()
    let verified = dir.appendingPathComponent(file.name)
    if offer.listen {
      // fetch verified the exact offer digest and byte count in our private staging directory.
      try ReviewAudioFiles.commitMix(verified, sha: offer.sha256, root: root)
    } else {
      try ReviewAudioFiles.load(offer, from: verified, root: root)
    }
  }
  // A downloaded review copy can be restored only to its original content address.
  // The event store, reply slot and outgoing attachments are never repair targets.
  static func repairMedia(_ source: URL, target: URL, corrupt: String) throws {
    let name = target.lastPathComponent, dir = target.deletingLastPathComponent()
    let library = dir.lastPathComponent
    // Read fresh filesystem metadata even if this URL was cached before a replacement.
    let fm = FileManager.default
    guard DeskStore.valid(library), DeskStore.blob(name),
          try fm.attributesOfItem(atPath: dir.path)[.type] as? FileAttributeType == .typeDirectory,
          try fm.attributesOfItem(atPath: target.path)[.type] as? FileAttributeType == .typeRegular,
          try fm.attributesOfItem(atPath: source.path)[.type] as? FileAttributeType == .typeRegular,
          dir.standardizedFileURL.path == DeskStore.base.appendingPathComponent(library).standardizedFileURL.path,
          !name.hasPrefix(corrupt + "."),
          try Source.identify(Review.regularFile(source), name: name).sha256 == String(name.prefix(64)),
          try Source.identify(Review.regularFile(URL(fileURLWithPath: target.path)), name: name).sha256 == corrupt
    else { throw ReviewError("The review copy changed. Sync and reopen the review.") }
    try Task.checkCancellation()
    _ = try FileManager.default.replaceItemAt(target, withItemAt: source)
  }

  // Called only when opening one review. A healthy cached copy needs neither
  // credentials nor a network connection. Hash each unique file in chunks.
  static func openMedia(_ item: DeskItem, root: URL, state: DeskRequest.State?,
                        protect: @escaping @MainActor @Sendable () throws -> Set<String>) async throws {
    let id = root.lastPathComponent
    var damaged = [String: String](), missing = Set<String>()
    for name in Set(item.media.map(\.file)) {
      guard DeskStore.blob(name) else { throw ReviewError("Check the media reference.") }
      let file = root.appendingPathComponent(name)
      if FileManager.default.fileExists(atPath: file.path) {
        let hash = try Source.identify(Review.regularFile(file), name: name).sha256
        if hash != String(name.prefix(64)) { damaged[name] = hash }
      } else { missing.insert(name) }
    }
    guard !damaged.isEmpty || !missing.isEmpty else { return }
    let files = missing.union(damaged.keys)
    let binding = try load(id)
    let api = try await binding.session()
    let listing = try await api.list(native: true, library: id)
    let stage = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try LocalReviews.ensureDirectory(stage)
    defer { try? FileManager.default.removeItem(at: stage) }
    for name in files {
      try Task.checkCancellation()
      guard let remote = listing[name] else {
        throw ReviewError("This review file is missing from Drive. Sync and reopen the review.")
      }
      try await api.fetch(remote, to: stage, library: id)
    }
    // Re-read the live assignment after any lengthy transfer. Unrelated index
    // updates are harmless, but the selected item and its status must match.
    let fresh = try await api.list(native: true, library: id)
    guard let header = fresh["production.json"] else { throw ReviewError("Sync to refresh the review library.") }
    try await api.fetch(header, to: stage, library: id)
    let manifest = try DeskStore.manifest(DeskStore.bytes(stage.appendingPathComponent("production.json")))
    let connection = try load(id)
    guard manifest.id == id, manifest.items.contains(item), manifest.requests[item.id]?.state == state,
          files.allSatisfy({ fresh[$0]?.sha256Checksum == String($0.prefix(64)) }),
          connection.drive.folder == binding.drive.folder, connection.drive.refresh == binding.drive.refresh
    else { throw ReviewError("This review changed. Sync and reopen the current review.") }
    let group = damaged.isEmpty ? DeskStore.FeedbackGroups() : try DeskStore.feedbackGroups(root, manifest)
    guard group.damaged.isEmpty else { throw ReviewError("Check damaged feedback before replacing this file.") }
    let saved = (group.active + group.held).flatMap(\.attachments)
    let protected = try await protect()
    guard protected.union(saved).isDisjoint(with: files) else {
      throw ReviewError("This file also belongs to feedback. Keep the original and check the saved submission.")
    }
    for name in files {
      try Task.checkCancellation()
      let source = stage.appendingPathComponent(name), target = root.appendingPathComponent(name)
      if let corrupt = damaged[name] {
        try repairMedia(source, target: target, corrupt: corrupt)
      } else {
        try FileManager.default.moveItem(at: source, to: target)
      }
    }
  }

  func media(_ item: DeskItem, root: URL, episode: EpisodeDownload? = nil) async throws {
    let api = try await session()
    let listing = try await api.list(native: true, library: root.lastPathComponent)
    for blob in item.media {
      guard let remote = listing[blob.file], DeskStore.blob(blob.file) else {
        throw ReviewError("This item is missing from the connected Drive folder. Refresh the library.")
      }
      try await episode?.validate()
      try await api.fetch(remote, to: root, library: root.lastPathComponent, episode: episode)
    }
  }
}

// Short-lived access is kept in memory only, scoped to one refresh credential.
private actor DriveAccess {
  static let shared = DriveAccess()
  private var cached: (String, Date, String)?
  func session(_ drive: DeskDrive) async throws -> DeskDrive.Session {
    let key = DeskStore.hash(Data((drive.client + ":" + drive.refresh).utf8))
    if let (saved, until, access) = cached, key == saved, until > Date() {
      return .init(access: access, folder: drive.folder)
    }
    let response = try await DeskDrive.token(["grant_type": "refresh_token",
      "client_id": drive.client, "refresh_token": drive.refresh])
    guard let access = response["access_token"] as? String else { throw ReviewError("Sign in to Drive again.") }
    cached = (key, Date().addingTimeInterval(min(3300, (response["expires_in"] as? Double ?? 0) - 60)), access)
    return .init(access: access, folder: drive.folder)
  }
}

extension DriveLibrary {
  // Only inspect the previously selected name in the original folder.
  // A replacement also needs the device's signed empty packet below.
  func returnFile(_ listing: [String: DeskDrive.File], doc: DeskManifest,
                  link: FeedbackLink?, selecting: Bool) throws -> DeskDrive.File {
    if let existing = listing.values.first(where: { $0.id == replyID }) {
      guard Self.feedbackName(existing.name), replyName == nil || existing.name == replyName
      else { throw ReviewError("Invalid return file.") }
      return existing
    }
    guard !selecting, writable, replyID != nil, let link, link.direct == true,
      doc.processingDevices?.contains(link.identifier) == true,
      let replyName, Self.feedbackName(replyName),
      let file = listing[replyName], file.parents == [drive.folder],
      let digest = file.sha256Checksum, listing.values.filter({ $0.sha256Checksum == digest }).count == 1
    else { throw ReviewError("Reconnect this device’s Drive feedback file.") }
    return file
  }

  // The signed packet is exactly the one the mounted-folder receiver understands.
  // Never create another return file or write unpaired, loose events to Drive.
  func send(_ doc: DeskManifest, root: URL, author: String, link: FeedbackLink?,
            selecting: Bool = false,
            remember: @escaping @MainActor @Sendable (DriveLibrary) throws -> Void = { _ in },
            authorize: @escaping @MainActor @Sendable (DriveLibrary) throws -> Void = { _ in }) async throws -> FeedbackLink {
    guard writable, let replyID, selecting || link != nil else { throw ReviewError("Select this device’s feedback file.") }
    let api = try await session()
    let listing = try await api.list(native: true, library: doc.id)
    if let latest = listing["production.json"]?.sha256Checksum, doc.reported != nil {
      let cached = try DeskStore.bytes(root.appendingPathComponent("production.json"))
      guard DeskStore.hash(cached) == latest else {
        throw ReviewError("The library changed during delivery. Sync again. Your feedback is saved.")
      }
    }
    let file = try returnFile(listing, doc: doc, link: link, selecting: selecting)
    guard let size = Int(file.size ?? ""), (1...64_000_000).contains(size)
    else { throw ReviewError("Reconnect this device’s Drive feedback file.") }
    let dir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try LocalReviews.ensureDirectory(dir)
    defer { try? FileManager.default.removeItem(at: dir) }
    try await api.fetch(file, to: dir, library: doc.id)
    let path = dir.appendingPathComponent(file.name)
    let bytes = try Data(contentsOf: path)
    if file.id != replyID {
      let index = try DeskStore.bytes(root.appendingPathComponent("production.json"))
      let published = try DeskStore.manifest(index)
      guard let link, try link.matchesSignedReturn(bytes, library: doc.id, author: author),
        published.id == doc.id, published.processingDevices?.contains(link.identifier) == true,
        DeskStore.hash(index) == listing["production.json"]?.sha256Checksum
      else { throw ReviewError("Reconnect this device’s Drive feedback file.") }
    }
    let result = try FeedbackLink.send(doc, from: root, author: author, link: link, staged: path)
    guard replySlot == nil || replySlot == result.slot else {
      throw ReviewError("Choose this device’s original feedback file.")
    }
    let payload = try Data(contentsOf: path)
    // Commit the authenticated ID before the conditional write. If Drive
    // accepts it but the reply is lost, retry against that same file.
    let next = DriveLibrary(drive: drive, writable: writable, replyID: file.id, replyName: file.name,
                            replySlot: result.slot)
    let bind: @MainActor @Sendable () throws -> Void = {
      try authorize(self)
      if file.id != replyID || file.name != replyName {
        try remember(next)
        try authorize(next)
      }
    }
    if payload != bytes {
      // Drive v2 exposes a resource ETag. A download response can instead
      // carry a representation tag or no tag at all.
      struct Metadata: Decodable {
        struct Parent: Decodable { let id: String }
        let id, title, sha256Checksum: String
        let parents: [Parent]
        var etag: String?
        func matches(_ file: DeskDrive.File, folder: String, checksum: String) -> Bool {
          id == file.id && title == file.name && parents.map { $0.id } == [folder] && sha256Checksum == checksum
        }
      }
      let fields = "supportsAllDrives=true&fields=id,title,sha256Checksum,parents(id),etag"
      let meta = URL(string: "https://www.googleapis.com/drive/v2/files/" + file.id + "?" + fields)!
      let (info, state) = try await DriveTransfers.shared.metadata(api.request(meta), library: doc.id)
      guard (state as? HTTPURLResponse)?.statusCode == 200,
        let current = try? JSONDecoder().decode(Metadata.self, from: info),
        current.matches(file, folder: drive.folder, checksum: DeskStore.hash(bytes)), let tag = current.etag, !tag.isEmpty, tag != "*"
      else { throw ReviewError("The feedback file changed. Sync again to check the latest copy.") }
      let endpoint = "https://www.googleapis.com/upload/drive/v2/files/" + file.id + "?uploadType=media&" + fields
      var req = try api.request(URL(string: endpoint)!)
      req.httpMethod = "PUT"
      req.setValue(tag, forHTTPHeaderField: "If-Match")
      req.setValue("application/json", forHTTPHeaderField: "Content-Type")
      try Task.checkCancellation()
      let (data, reply) = try await DriveTransfers.shared.upload(req, file: path, library: doc.id,
                                                                  authorize: bind)
      guard (reply as? HTTPURLResponse)?.statusCode == 200,
        let written = try? JSONDecoder().decode(Metadata.self, from: data),
        written.matches(file, folder: drive.folder, checksum: DeskStore.hash(payload))
      else { throw ReviewError("Drive did not confirm the update. Your feedback is saved. Sync before retrying.") }
    } else if file.id != replyID || file.name != replyName {
      try await bind()
    }
    return result
  }
}

extension ProductionDesk {
  var usesDrive: Bool { doc.map { DriveLibrary.active($0.id) } ?? false }
  func useFiles() {
    guard !busy, let id = doc?.id else { return }
    setBackground(false)
    DriveTransfers.shared.cancel(library: id)
    clearProductionSystem()
    DriveLibrary.forget(id)
    indexIssue = nil
    sendIssue = nil
    status = indexOnly ? "Using Files" : "Offline · open production.json"
  }
  func connectDrive(_ binding: DriveLibrary) async throws {
    guard !busy else { throw ReviewError("Wait for Sync to finish.") }
    busy = true
    defer { busy = false }
    let transfer = BackgroundTransfer.hold("Connect review library")
    defer { transfer.finish() }
    try await refreshDrive(binding, connecting: true, quiet: false)
  }
}

extension DriveLibrary {
  func checkReturn(_ file: DeskDrive.File, api: DeskDrive.Session, doc: DeskManifest,
                   previous: FeedbackLink?) async throws -> Self {
    struct Header: Decodable { let format, library, slot: String; let key, body, signature: Data? }
    guard let size = Int(file.size ?? ""), (1...64_000_000).contains(size) else {
      throw ReviewError("Unexpected feedback file size.")
    }
    guard writable, file.id == replyID, file.parents == [drive.folder], api.folder == drive.folder,
      Self.feedbackName(file.name), replyName == nil || replyName == file.name
    else { throw ReviewError("Invalid return file.") }
    let dir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try LocalReviews.ensureDirectory(dir)
    defer { try? FileManager.default.removeItem(at: dir) }
    try await api.fetch(file, to: dir, library: doc.id)
    let bytes = try Data(contentsOf: dir.appendingPathComponent(file.name))
    guard let packet = try? JSONDecoder().decode(Header.self, from: bytes),
      packet.format == "feedback-v1", packet.library == doc.id, UUID(uuidString: packet.slot) != nil,
      replySlot == nil || replySlot == packet.slot,
      packet.key == nil ? (packet.body == nil && packet.signature == nil)
        : packet.key == (try? FeedbackLink.key(doc.id, create: false).publicKey.derRepresentation)
    else { throw ReviewError("The feedback file belongs to another device or library.") }
    if let previous {
      let key = try FeedbackLink.key(doc.id, create: false).publicKey.derRepresentation
      guard previous.slot == packet.slot, previous.code == String(DeskStore.hash(key).prefix(20)).uppercased()
      else { throw ReviewError("Choose this device’s original feedback file.") }
    }
    var checked = self
    checked.replyName = file.name
    checked.replySlot = packet.slot
    return checked
  }
}

struct DriveSetup: View {
  @ObservedObject var desk: ProductionDesk
  @Environment(\.dismiss) private var dismiss
  @State private var login = DriveLogin()
  @State private var writable = false
  @State private var access: DriveLibrary?
  @State private var choices: [DriveLibrary.Choice] = []
  @State private var selected: DriveLibrary.Choice?
  @State private var returns: [DeskDrive.File] = []
  @State private var reply = ""
  @State private var working = false
  @State private var issue: String?

  private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
    working = true
    issue = nil
    Task { @MainActor in
      defer { working = false }
      do { try await operation() }
      catch { issue = error.localizedDescription }
    }
  }
  var body: some View {
    NavigationStack {
      Form {
        if !DriveLogin.configured {
          Section("Google sign-in isn’t configured") {
            Text("This build needs a registered Google iOS client. Use Files until your operator supplies a configured build.")
          }
        } else if let access {
          Section("Choose a review library") {
            if choices.isEmpty { Text("No review libraries found. Check your Google account and folder access.") }
            ForEach(choices) { choice in
              Button {
                perform {
                  selected = nil
                  returns = []
                  reply = ""
                  if writable {
                    let api = try await access.choosing(choice.id).session()
                    let listing = try await api.list(native: true)
                    returns = listing.values.filter { DriveLibrary.feedbackName($0.name) }.sorted { $0.name < $1.name }
                  }
                  selected = choice
                }
              } label: {
                VStack(alignment: .leading) {
                  Text(choice.name)
                  Text("Updated " + choice.updated + " · " + String(choice.id.suffix(8))).font(.caption)
                }
              }
            }
          }
          if let selected {
            Section(selected.name) {
              if writable {
                Text("Choose this device’s dedicated return file. Connecting enables Auto-Send for saved and future feedback.")
                Picker("Feedback file", selection: $reply) {
                  Text("Choose a file").tag("")
                  ForEach(returns, id: \.id) { file in Text(file.name).tag(file.id) }
                }
                if returns.isEmpty { Text("Ask production to prepare a device feedback file in this folder.") }
              } else {
                Text("Drive supplies the library and media. Existing Files Auto-Send stays in use if connected.")
              }
              Button(writable ? "Connect and enable Auto-Send" : "Connect library") {
                perform {
                  var binding = access.choosing(selected.id)
                  binding.replyID = writable ? reply : nil
                  binding.replyName = returns.first(where: { $0.id == binding.replyID })?.name
                  try await desk.connectDrive(binding)
                  dismiss()
                }
              }.disabled((writable && reply.isEmpty) || desk.busy)
            }
          }
          Button("Change account or access") { self.access = nil; selected = nil; choices = []; reply = "" }
        } else {
          Section("Google Drive") {
            Text("Find folders containing production.json. Open the library, recordings and media directly on this device.")
            Toggle("Send feedback directly through Drive", isOn: $writable)
            Text(writable
              ? "Google grants read and write access across Drive. fesReview writes only to the device feedback file you choose. You can use read-only access instead."
              : "Google grants read access across Drive to find existing review libraries. fesReview searches for production.json and reads review content in the folder you select.")
              .font(.footnote)
            Button("Sign in with Google") {
              perform {
                let credential = try await login.signIn("discovery", grant: writable ? .sync : .read)
                let binding = DriveLibrary(drive: credential, writable: writable)
                choices = try await binding.discover()
                access = binding
              }
            }
          }
        }
        if working { ProgressView("Checking Google Drive…") }
        if let issue { Text(issue).foregroundStyle(.orange) }
      }
      .disabled(working)
      .navigationTitle("Google Drive")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar { Button("Close") { dismiss() }.disabled(working) }
    }.interactiveDismissDisabled(working)
  }
}

// Optional, read-only owner display. This query never participates in index
// admission, feedback selection or authority to make a production decision.
struct DriveAccessDenied: LocalizedError {
  var errorDescription: String? { "Drive access is unavailable. Check the connection and folder permissions." }
  static func check(_ response: URLResponse, oauth: Bool = false) throws {
    guard let code = (response as? HTTPURLResponse)?.statusCode else { return }
    if [401, 403, 404].contains(code) || (oauth && code == 400) { throw DriveAccessDenied() }
  }
}

private enum SystemScopeError: Error { case changed, missing }

enum ProductionSystemIssue {
  case message(String), libraryChanged, syncFailed

  var needsLibrary: Bool {
    if case .message = self { return false }
    return true
  }
  var text: String {
    switch self {
    case .message(let message): message
    case .libraryChanged: "The library changed. Update it to check your access and see the current report."
    case .syncFailed: "Couldn’t update the library. Check your Drive connection and try again."
    }
  }
}

struct SystemFile: Equatable {
  static let name = "production-system.json"
  static let limit = 128 * 1024
  let id, hash: String
  let size: Int

  init(_ page: DeskDrive.Page, folder: String) throws {
    guard page.incompleteSearch != true, page.nextPageToken == nil, page.files.count == 1,
      let file = page.files.first, file.name == Self.name, file.parents == [folder],
      file.trashed == false, file.mimeType?.hasPrefix("application/vnd.google-apps.") == false,
      DriveLibrary.validID(file.id), let sha = file.sha256Checksum, DeskStore.blob(sha + ".wav"),
      let count = Int(file.size ?? ""), (1...Self.limit).contains(count)
    else { throw ReviewError("One verified system report is required.") }
    id = file.id
    hash = sha
    size = count
  }

  static func read(_ file: URL) throws -> Data {
    let file = try Review.regularFile(file)
    guard let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
          (1...limit).contains(size) else { throw ReviewError("Unexpected report size.") }
    return try Data(contentsOf: file)
  }

  static func decode(_ data: Data, library: String) throws -> ProductionReport {
    guard (1...limit).contains(data.count),
      let report = try? JSONDecoder().decode(ProductionReport.self, from: data),
      report.library == library else { throw ReviewError("Invalid system report.") }
    return report
  }

  func matches(_ data: Data) -> Bool { data.count == size && DeskStore.hash(data) == hash }
}

private extension DeskDrive.Session {
  func systemFile(library: String, index: String) async throws -> SystemFile {
    guard DriveLibrary.validID(folder) else { throw ReviewError("Invalid Drive folder.") }
    var parts = URLComponents(string: DeskDrive.api)!
    parts.queryItems = [
      "q": "'\(folder)' in parents and (name = '\(SystemFile.name)' or name = 'production.json') and trashed = false",
      "fields": "nextPageToken,incompleteSearch,files(id,name,size,sha256Checksum,parents,mimeType,trashed)",
      "pageSize": "3", "supportsAllDrives": "true", "includeItemsFromAllDrives": "true"
    ].map(URLQueryItem.init)
    var query = try request(parts.url!)
    query.cachePolicy = .reloadIgnoringLocalCacheData
    let (data, response) = try await DriveTransfers.shared.metadata(query, library: library, transient: true)
    try DriveAccessDenied.check(response)
    guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw ReviewError("Drive lookup failed.") }
    let page = try JSONDecoder().decode(DeskDrive.Page.self, from: data)
    let manifests = page.files.filter { $0.name == "production.json" }
    guard manifests.count == 1, let item = manifests.first, item.parents == [folder],
      item.trashed == false, item.sha256Checksum == index else { throw SystemScopeError.changed }
    let reports = page.files.filter { $0.name != "production.json" }
    if page.incompleteSearch != true, page.nextPageToken == nil, reports.isEmpty {
      throw SystemScopeError.missing
    }
    return try SystemFile(.init(nextPageToken: page.nextPageToken, files: reports,
      incompleteSearch: page.incompleteSearch), folder: folder)
  }

  func systemBytes(library: String, index: String, cached: Data?) async throws -> Data {
    let file = try await systemFile(library: library, index: index)
    if let cached, file.matches(cached) { return cached }
    try Task.checkCancellation()
    let url = URL(string: DeskDrive.api + "/" + file.id + "?alt=media&supportsAllDrives=true")!
    // Unlike immutable review assets this transient owner report must never
    // be adopted by a background transfer or retained after disconnection.
    let (bytes, result) = try await DriveTransfers.shared.productionStatus(request(url), library: library)
    try Task.checkCancellation()
    guard (result as? HTTPURLResponse)?.statusCode == 200, file.matches(bytes),
          try await systemFile(library: library, index: index) == file
    else { throw ReviewError("System report changed.") }
    return bytes
  }
}

extension ProductionDesk {
  private func reportScope(_ binding: DriveLibrary, library: String, device: String) -> String {
    let identity = [library, device, binding.drive.folder, binding.drive.refresh]
    return DeskStore.hash(Data(identity.joined(separator: "/").utf8))
  }

  var systemReportScopeIsCurrent: Bool {
    #if REVIEW_SMOKE && targetEnvironment(simulator)
    if ProcessInfo.processInfo.environment["REVIEW_SYSTEM"] == "fixture" { return true }
    #endif
    guard canSeeProductionSystem, let library = doc?.id, let device = autoLink?.identifier,
      let binding = try? DriveLibrary.load(library) else { return false }
    return productionSystemScope == reportScope(binding, library: library, device: device)
  }

  func clearProductionSystem(_ issue: ProductionSystemIssue? = nil) {
    productionSystemTransfer?.cancel()
    productionSystemTransfer = nil
    productionSystemRefresh = nil
    productionSystemScope = nil
    productionSystemData = nil
    productionSystem = nil
    systemIssue = issue
  }

  func syncProductionLibrary() async {
    guard !busy, productionSystemRefresh == nil, systemIssue?.needsLibrary == true,
          canSeeProductionSystem, let library = doc?.id, usesDrive else { return }
    busy = true
    defer { busy = false }
    do {
      let binding = try DriveLibrary.load(library)
      try await refreshDrive(binding, connecting: false, quiet: true, indexOnlyRead: true)
    } catch is CancellationError {
      return
    } catch {
      guard doc?.id == library, canSeeProductionSystem, usesDrive else { return }
      if error is DriveAccessDenied { clearProductionSystem(.message(error.localizedDescription)) }
      else { clearProductionSystem(.syncFailed) }
      return
    }
    guard doc?.id == library, canSeeProductionSystem, usesDrive else { return }
    await refreshProductionSystem()
  }

  func monitorProductionSystem(library: String) async {
    #if REVIEW_SMOKE && targetEnvironment(simulator)
    // The transport harness advances the synthetic service explicitly.
    if ProcessInfo.processInfo.environment["REVIEW_DESK_CHECK"] != nil { return }
    #endif
    while !Task.isCancelled && doc?.id == library && canSeeProductionSystem {
      // A foreground library sync often starts on the same activation.
      // Recheck promptly when it finishes instead of missing a whole poll.
      let waiting = busy || productionSystemRefresh != nil
      if !waiting { await refreshProductionSystem() }
      do { try await Task.sleep(for: .seconds(waiting ? 1 : 45)) } catch { return }
    }
  }

  func refreshProductionSystem() async {
    guard canSeeProductionSystem, let library = doc?.id, let device = autoLink?.identifier,
          let index = systemIndexDigest, usesDrive else {
      clearProductionSystem(.message("Connect the owner’s Google Drive library to see production."))
      return
    }
    guard let binding = try? DriveLibrary.load(library) else {
      clearProductionSystem(.message("Reconnect Google Drive to refresh production."))
      return
    }
    let scope = reportScope(binding, library: library, device: device)
    if productionSystemScope != scope {
      if productionSystemScope != nil { clearProductionSystem() }
      productionSystemScope = scope
    }
    guard productionSystemRefresh == nil else { return }
    let token = UUID()
    productionSystemRefresh = token
    defer {
      if productionSystemRefresh == token {
        productionSystemRefresh = nil
        productionSystemTransfer = nil
      }
    }
    func current() -> Bool {
      productionSystemRefresh == token && doc?.id == library && autoLink?.identifier == device &&
        index == systemIndexDigest && systemReportScopeIsCurrent
    }
    do {
      let session = try await binding.session()
      guard current(), !Task.isCancelled else { return }
      // Match the authority already applied on this device. Never load a new
      // report after access has changed without first syncing the catalog.
      let local = file("production.json")
      let cachedIndex = try await Task.detached { try DeskStore.hash(DeskStore.bytes(local)) }.value
      guard current(), !Task.isCancelled else { return }
      guard cachedIndex == index else { throw SystemScopeError.changed }
      let transfer = Task { [cached = productionSystemData] in
        try await session.systemBytes(library: library, index: index, cached: cached)
      }
      productionSystemTransfer = transfer
      let bytes = try await withTaskCancellationHandler {
        try await transfer.value
      } onCancel: { transfer.cancel() }
      guard current(), !Task.isCancelled else { return }
      let report = try SystemFile.decode(bytes, library: library)
      let latest = Int(Date().timeIntervalSince1970) + 60
      let previous = lastSystemChecks[scope] ?? 0
      let checked = report.productionSystemV1.checked
      guard checked <= latest, previous > latest || checked >= previous
      else { throw ReviewError("Report is older than the saved copy or ahead of the device clock.") }
      productionSystemData = bytes
      lastSystemChecks[scope] = checked
      productionSystem = report
      systemIssue = nil
    } catch let denial as DriveAccessDenied {
      if productionSystemRefresh == token { clearProductionSystem(.message(denial.localizedDescription)) }
    } catch SystemScopeError.missing {
      if productionSystemRefresh == token {
        clearProductionSystem(.message("The report is unavailable. Check access or refresh to retry."))
      }
    } catch SystemScopeError.changed {
      if productionSystemRefresh == token {
        clearProductionSystem(.libraryChanged)
      }
    } catch {
      if current(), !Task.isCancelled, systemIssue?.needsLibrary != true {
        systemIssue = .message(productionSystem == nil ? "No verified production report yet. Try refreshing."
          : "Couldn’t refresh. Showing the last saved production report.")
      }
    }
  }
}

#if REVIEW_SMOKE && targetEnvironment(simulator)
extension ProductionDesk {
  func checkSystemTransport() async throws {
    let bytes = Data(#"{"library":"example","productionSystemV1":{"checked":100,"mode":"active","lanes":[]}}"#.utf8)
    for code in [200, 401, 403, 404, 503] {
      let response = HTTPURLResponse(url: URL(string: DeskDrive.api)!, statusCode: code,
        httpVersion: nil, headerFields: nil)!
      let allowed = (try? DriveAccessDenied.check(response)) != nil
      guard allowed == (code == 200 || code == 503) else { throw ReviewError("Drive access check lost.") }
    }
    productionSystemData = bytes
    productionSystem = try SystemFile.decode(bytes, library: "example")
    productionSystemScope = "fixture"
    productionSystemRefresh = UUID()
    clearProductionSystem()
    guard productionSystemData == nil, productionSystem == nil, productionSystemScope == nil,
          productionSystemRefresh == nil else { throw ReviewError("Protected report survived disconnection.") }
    let hash = DeskStore.hash(bytes)
    var row = DeskDrive.File(name: SystemFile.name, id: "test", sha256Checksum: hash, size: String(bytes.count),
      parents: ["folder"], mimeType: "application/json", trashed: false)
    func manifest(_ rows: [DeskDrive.File]) throws -> SystemFile {
      try SystemFile(.init(nextPageToken: nil, files: rows), folder: "folder")
    }
    let file = try manifest([row])
    guard file.matches(bytes), !file.matches(Data(bytes.reversed())),
      (try? manifest([row,row])) == nil, (try? manifest([])) == nil,
      try SystemFile.decode(bytes, library: "example").productionSystemV1.checked == 100,
      (try? SystemFile.decode(bytes, library: "other")) == nil,
      (try? SystemFile.decode(Data(count: SystemFile.limit + 1), library: "example")) == nil
    else { throw ReviewError("Optional report scope or checksum failed.") }
    let api = DeskDrive.Session(access: "synthetic", folder: "selected")
    let network = DeskDrive.network
    let index = Data("fixture catalog".utf8)
    let digest = DeskStore.hash(index)
    await network.set([SystemFile.name: bytes, "production.json": index])
    let first = try await api.systemBytes(library: "example", index: digest, cached: nil)
    let unchanged = try await api.systemBytes(library: "example", index: digest, cached: first)
    let update = Data(#"{"library":"example","productionSystemV1":{"checked":101,"mode":"paused","lanes":[]}}"#.utf8)
    await network.set([SystemFile.name: update, "production.json": index])
    let second = try await api.systemBytes(library: "example", index: digest, cached: first)
    guard (try? await api.systemBytes(library: "example", index: hash, cached: first)) == nil
    else { throw ReviewError("Stale access loaded a new system report.") }
    await network.set([:])
    guard first == bytes, unchanged == bytes, second == update,
      (try? await api.systemBytes(library: "example", index: digest, cached: first)) == nil
    else { throw ReviewError("System-only refresh failed or missing report appeared current.") }
    row.parents = ["another"]
    guard (try? manifest([row])) == nil else { throw ReviewError("Report crossed Drive folders.") }
  }
}
#endif
