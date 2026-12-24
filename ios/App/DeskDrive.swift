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
  func signIn(_ folder: String) async throws -> DeskDrive {
    guard DeskStore.valid(folder),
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
      "scope": "https://www.googleapis.com/auth/drive.file", "prompt": "consent",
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
    guard let refresh = answer["refresh_token"] as? String else {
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

struct DeskDrive: Codable {
  let client, folder, refresh: String
  static let network = URLSession(
    configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)
  static let api = "https://www.googleapis.com/drive/v3/files"
  static func token(_ values: [String: String]) async throws -> OTObject {
    var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
    request.httpMethod = "POST"
    request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    var body = URLComponents()
    body.queryItems = values.map(URLQueryItem.init)
    request.httpBody = body.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B").data(
      using: .utf8)
    let (data, response) = try await network.data(for: request)
    guard (response as? HTTPURLResponse)?.statusCode == 200,
      let result = try JSONSerialization.jsonObject(with: data) as? OTObject
    else { throw ReviewError("Drive access expired. Sign in again.") }
    return result
  }
  struct File: Decodable {
    let name, id: String
    let sha256Checksum: String?
    let size: String?
  }
  struct Page: Decodable {
    let nextPageToken: String?
    let files: [File]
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
    func list() async throws -> [String: File] {
      var cursor: String?
      var items = [String: File]()
      repeat {
        var parts = URLComponents(string: DeskDrive.api)!
        parts.queryItems = [
          "q": "'\(folder)' in parents and trashed = false",
          "fields": "nextPageToken,files(id,name,size,sha256Checksum)", "pageSize": "1000",
          "supportsAllDrives": "true", "includeItemsFromAllDrives": "true",
        ].map(URLQueryItem.init)
        if let cursor { parts.queryItems?.append(URLQueryItem(name: "pageToken", value: cursor)) }
        let (data, response) = try await network.data(for: request(parts.url!))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
          throw ReviewError("Drive folder not accessible.")
        }
        let page = try JSONDecoder().decode(Page.self, from: data)
        for f in page.files
        where f.name == "production.json" || DeskStore.blob(f.name)
          || f.name.range(
            of: #"^(event|receipt)-[A-Za-z0-9_-]{1,96}\.json\z"#, options: .regularExpression)
            != nil
        {
          guard DeskStore.valid(f.id), items[f.name] == nil else {
            throw ReviewError("Duplicate or invalid Drive entry. Check the exchange folder.")
          }
          items[f.name] = f
        }
        cursor = page.nextPageToken
      } while cursor != nil
      return items
    }
    func fetch(_ f: File, to root: URL) async throws {
      let target = root.appendingPathComponent(f.name)
      if FileManager.default.fileExists(atPath: target.path) {
        if try Source.identify(Review.regularFile(target), name: f.name).sha256 == f.sha256Checksum
        {
          return
        }
        guard f.name == "production.json" else {
          throw ReviewError("A published Drive file changed.")
        }
      }
      guard let size = UInt64(f.size ?? ""),
        size <= (DeskStore.blob(f.name) ? 16_000_000_000 : 16_000_000)
      else {
        throw ReviewError("Unexpected Drive file size.")
      }
      let url = URL(string: DeskDrive.api + "/" + f.id + "?alt=media&supportsAllDrives=true")!
      let (tmp, res) = try await network.download(for: request(url))
      defer { try? FileManager.default.removeItem(at: tmp) }
      guard (res as? HTTPURLResponse)?.statusCode == 200,
        try Source.identify(tmp, name: f.name).sha256 == f.sha256Checksum
      else { throw ReviewError("Drive download failed verification.") }
      if f.name == "production.json" {
        try DeskStore.bytes(tmp).write(to: target, options: .atomic)
      } else {
        try FileManager.default.moveItem(at: tmp, to: target)
      }
    }
    func send(_ file: URL, known: [String: File]) async throws {
      let name = file.lastPathComponent
      let info = try Source.identify(Review.regularFile(file), name: name)
      if let remote = known[name] {
        guard remote.sha256Checksum == info.sha256 else {
          throw ReviewError("Different feedback already exists. Both copies were kept.")
        }
        return
      }
      var initReq = try request(
        URL(
          string:
            "https://www.googleapis.com/upload/drive/v3/files?uploadType=resumable&supportsAllDrives=true&fields=id,name,sha256Checksum"
        )!)
      initReq.httpMethod = "POST"
      initReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
      initReq.setValue(String(info.size_bytes), forHTTPHeaderField: "X-Upload-Content-Length")
      initReq.httpBody = try JSONSerialization.data(
        withJSONObject: ["name": name, "parents": [folder]] as OTObject)
      let (_, res) = try await network.data(for: initReq)
      guard let http = res as? HTTPURLResponse, http.statusCode == 200,
        let raw = http.value(forHTTPHeaderField: "Location"), let url = URL(string: raw)
      else { throw ReviewError("Drive refused the upload.") }
      var req = try request(url)
      req.httpMethod = "PUT"
      let (data, done) = try await network.upload(for: req, fromFile: file)
      guard let code = (done as? HTTPURLResponse)?.statusCode, (200...201).contains(code),
        let f = try? JSONDecoder().decode(File.self, from: data), f.name == name,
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
    let remote = try await session.list()
    guard let manifest = remote["production.json"] else {
      throw ReviewError("No accessible production index in this Drive folder.")
    }
    let mirror = DeskStore.base.appendingPathComponent(".remote-" + folder, isDirectory: true)
    try LocalReviews.ensureDirectory(mirror)
    try await session.fetch(manifest, to: mirror)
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
      try await session.fetch(f, to: mirror)
      if name.hasPrefix("event-") {
        let e = try DeskStore.event(DeskStore.bytes(mirror.appendingPathComponent(name)), doc)
        blobs.formUnion(e.attachments)
      }
    }
    for name in blobs {
      guard let f = remote[name] else { throw ReviewError("Waiting for a Drive attachment.") }
      try await session.fetch(f, to: mirror)
    }
    _ = try DeskStore.refresh(mirror, local: root, expected: doc.id, request: request)
    var sent = Set<String>()
    for e in try DeskStore.events(root, doc) where e.author == ProductionDesk.author {
      if FileManager.default.fileExists(
        atPath: root.appendingPathComponent("receipt-" + e.id + ".json").path)
      {
        continue
      }
      for name in e.attachments + ["event-\(e.id).json"] where sent.insert(name).inserted {
        try await session.send(root.appendingPathComponent(name), known: remote)
      }
    }
    return doc
  }
}
