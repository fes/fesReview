#if REVIEW_SMOKE && targetEnvironment(simulator)
  import AVFoundation
  import Combine
  import ZIPFoundation
  import SwiftUI

  // This build has no live Drive transport. Exercise URL construction, download
  // validation and conditional device updates with in-memory synthetic replies.
  actor SyntheticDrive {
    private var files: [String: Data] = [:]
    private var conflict = false
    private var loseReply = false
    private(set) var updates = 0
    private(set) var creations = 0
    private var creating: (String, String)?
    private var committed = Set<String>()
    func set(_ values: [String: Data], conflict: Bool = false, loseReply: Bool = false) {
      files = values
      self.conflict = conflict
      self.loseReply = loseReply
    }
    func feedback() -> Data? { files["phone-feedback.json"] }
    private func reply(_ url: URL, _ code: Int = 200) -> URLResponse {
      HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)!
    }
    private func metadata(_ bytes: Data) throws -> Data {
      try JSONSerialization.data(withJSONObject: ["id":"slot", "title":"phone-feedback.json",
        "etag":"exact", "parents":[["id":"selected"]], "sha256Checksum":DeskStore.hash(bytes)] as [String:Any])
    }
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
      let url = request.url!
      if url.host == "oauth2.googleapis.com" {
        return (try JSONSerialization.data(withJSONObject: ["access_token":"synthetic"]), reply(url))
      }
      guard url.host == "www.googleapis.com",
        request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic"
      else { throw ReviewError("Unexpected Drive destination.") }
      if url.path == "/drive/v3/files/generateIds" {
        return (try JSONSerialization.data(withJSONObject: ["ids":[UUID().uuidString]]), reply(url))
      }
      if url.path == "/drive/v3/files" {
        let entries = files.map { name, data in
          ["id":name == "phone-feedback.json" ? "slot" : DeskStore.hash(Data(name.utf8)),
           "name":name, "parents":["selected"], "trashed":false, "mimeType":"application/octet-stream",
           "size":String(data.count), "sha256Checksum":DeskStore.hash(data)] as [String:Any]
        }
        return (try JSONSerialization.data(withJSONObject: ["files":entries]), reply(url))
      }
      if url.path == "/drive/v3/files/selected" {
        return (try JSONSerialization.data(withJSONObject: ["id":"selected", "name":"Trial",
          "trashed":false, "mimeType":"application/vnd.google-apps.folder"] as [String:Any]), reply(url))
      }
      if let value = files["phone-feedback.json"], url.lastPathComponent == "slot" {
        if url.path.contains("/v2/") { return (try metadata(value), reply(url)) }
        return (value, reply(url))
      }
      throw ReviewError("Unexpected test request.")
    }
    func download(for request: URLRequest) async throws -> (URL, URLResponse) {
      let url = request.url!
      guard let match = files.first(where: { ($0.key == "phone-feedback.json" ? "slot" : DeskStore.hash(Data($0.key.utf8))) == url.lastPathComponent })
        else { throw ReviewError("Missing synthetic media.") }
      let output = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try match.value.write(to: output)
      return (output, reply(url))
    }
    func upload(for request: URLRequest, from: Data) async throws -> (Data, URLResponse) {
      let url = request.url!
      if url.path == "/upload/drive/v3/files" {
        if request.httpMethod == "POST" {
          let header = try JSONSerialization.jsonObject(with: from) as? [String:Any]
          guard let id = header?["id"] as? String, header?["parents"] as? [String] == ["selected"], let name = header?["name"] as? String
          else { throw ReviewError("Wrong legacy upload metadata.") }
          if committed.contains(id) { return (Data(), reply(url, 409)) }
          creating = (name, id)
          let location = "https://www.googleapis.com/upload/drive/v3/files?uploadType=resumable&upload_id=fixture"
          return (Data(),HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Location":location])!)
        }
        guard request.httpMethod == "PUT", let (name, id) = creating, DriveTransfers.resumable(url)
        else { throw ReviewError("No upload session.") }
        creating = nil
        committed.insert(id)
        creations += 1
        files[name] = from
        return (try JSONSerialization.data(withJSONObject: ["name":name,"id":id,"sha256Checksum":DeskStore.hash(from)]),reply(url))
      }
      guard url.path == "/upload/drive/v2/files/slot", request.httpMethod == "PUT",
        request.value(forHTTPHeaderField: "If-Match") == "exact" else { throw ReviewError("Unbound Drive write.") }
      if conflict { return (Data(), reply(url, 412)) }
      updates += 1
      files["phone-feedback.json"] = from
      if loseReply {
        loseReply = false
        throw URLError(.networkConnectionLost)
      }
      return (try metadata(from), reply(url))
    }
    func upload(for request: URLRequest, fromFile: URL) async throws -> (Data, URLResponse) {
      try await upload(for: request, from: Data(contentsOf: fromFile))
    }
  }

  extension ProductionDesk {
    private func checkDriveMediaRepair() throws {
      let fm = FileManager.default
      let cache = DeskStore.base.appendingPathComponent(UUID().uuidString, isDirectory: true)
      try LocalReviews.ensureDirectory(cache)
      defer { try? fm.removeItem(at: cache) }
      let audio = Data("test recording".utf8), damaged = Data("incomplete".utf8)
      let old = DeskStore.hash(damaged)
      let target = cache.appendingPathComponent(DeskStore.hash(audio) + ".wav")
      let source = cache.appendingPathComponent("incoming")
      try damaged.write(to: target)
      try damaged.write(to: source)
      guard (try? DriveLibrary.repairMedia(source, target: target, corrupt: old)) == nil,
            try Data(contentsOf: target) == damaged
      else { throw ReviewError("Unverified media replaced the cached recording.") }
      try audio.write(to: source)
      guard (try? DriveLibrary.repairMedia(source, target: target, corrupt: DeskStore.hash(audio))) == nil,
            try Data(contentsOf: target) == damaged
      else { throw ReviewError("An old repair replaced changed media.") }
      try fm.removeItem(at: target)
      let other = cache.appendingPathComponent("other")
      try damaged.write(to: other)
      try fm.createSymbolicLink(at: target, withDestinationURL: other)
      try audio.write(to: source)
      guard (try? DriveLibrary.repairMedia(source, target: target, corrupt: old)) == nil,
            try fm.attributesOfItem(atPath: target.path)[.type] as? FileAttributeType == .typeSymbolicLink,
            try Data(contentsOf: other) == damaged
      else { throw ReviewError("Media repair followed a link.") }
      try fm.removeItem(at: target)
      try fm.createDirectory(at: target, withIntermediateDirectories: false)
      try audio.write(to: source)
      guard (try? DriveLibrary.repairMedia(source, target: target, corrupt: old)) == nil,
            try fm.attributesOfItem(atPath: target.path)[.type] as? FileAttributeType == .typeDirectory
      else { throw ReviewError("Media repair replaced a directory.") }
      try fm.removeItem(at: target)
      try damaged.write(to: target)
      try audio.write(to: source)
      try DriveLibrary.repairMedia(source, target: target, corrupt: old)
      guard try Data(contentsOf: target) == audio, try Data(contentsOf: other) == damaged
      else { throw ReviewError("The verified recording was not repaired in isolation.") }
    }

    private func checkDriveResume(_ binding: DriveLibrary, doc: DeskManifest, blank: Data,
                                  expected: FeedbackLink) async throws {
      let fixture = DeskDrive.network
      let api = try await binding.session()
      let mirror = DeskStore.base.appendingPathComponent(".remote-" + api.folder, isDirectory: true)
      try LocalReviews.ensureDirectory(mirror)
      let copy = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try LocalReviews.ensureDirectory(copy)
      defer { try? FileManager.default.removeItem(at: copy) }
      for prefix in ["receipt-", "event-"] {
        let name = prefix + UUID().uuidString + ".json"
        let target = mirror.appendingPathComponent(name)
        defer { try? FileManager.default.removeItem(at: target) }
        let local = copy.appendingPathComponent(name)
        let stale = Data("stale".utf8), fresh = Data("repaired".utf8)
        try stale.write(to: target)
        try stale.write(to: local)
        await fixture.set([name:fresh])
        guard let file = try await api.list(library: doc.id)[name] else { throw ReviewError("Missing mirror file.") }
        try await api.fetch(file, to: mirror, library: doc.id)
        guard try Data(contentsOf: target) == fresh,
          (try? await api.fetch(file, to: copy, library: doc.id)) == nil,
          try Data(contentsOf: local) == stale else { throw ReviewError("Drive overwrote local feedback.") }
      }
      let before = outgoing
      let updates = await fixture.updates
      // Relaunch after saving enrollment, then again after Drive accepted
      // the first write but before a successful reply reached the app.
      let saved = try JSONEncoder().encode(binding.initialLink(doc.id))
      func reopen() throws -> FeedbackLink { try JSONDecoder().decode(FeedbackLink.self, from: saved) }
      await fixture.set(["phone-feedback.json":blank], loseReply:true)
      guard try reopen().delivered == nil, try reopen().identifier == expected.identifier,
        (try? await binding.send(doc, root: root, author: Self.author, link: reopen())) == nil,
        await fixture.updates == updates + 1 else { throw ReviewError("Enrollment lost its slot.") }
      let resumed = try await binding.send(doc, root: root, author: Self.author, link: reopen())
      guard resumed.identifier == expected.identifier, resumed.delivered == expected.delivered,
        before == outgoing, await fixture.updates == updates + 1
      else { throw ReviewError("Interrupted enrollment duplicated feedback.") }
    }

    private func checkTransferScope(_ library: String, binding: DriveLibrary, bytes: Data) async throws {
      let transport = DriveTransfers.shared
      let network = DeskDrive.network
      let api = try await binding.session()
      let folder = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try LocalReviews.ensureDirectory(folder)
      defer { try? FileManager.default.removeItem(at: folder) }
      let name = "production.json"
      let checksum = DeskStore.hash(bytes)
      let file = DeskDrive.File(name: name, id: "index", sha256Checksum: checksum, size: String(bytes.count))
      let url = URL(string: DeskDrive.api + "/index?alt=media&supportsAllDrives=true")!
      let key = transport.downloadKey(url, library: library, checksum: checksum) + ".manual"
      let marker = URL.cachesDirectory.appendingPathComponent("DriveTransfers").appendingPathComponent(key + ".request")
      let orphan = folder.appendingPathComponent("orphan")
      try bytes.write(to: orphan)
      try Data("75".utf8).write(to: marker)
      transport.cancel(library: library, scheduledOnly: true)
      guard !DeskRefresh.enabled(library), (try? transport.quarantine(orphan,key:key,taskID:74)) == nil,
        FileManager.default.fileExists(atPath: marker.path) else { throw ReviewError("Lost manual transfer.") }
      try transport.quarantine(orphan,key:key,taskID:75)
      // Only the matching explicit request can adopt the completed index.
      try await DriveTransfers.$scheduled.withValue(true) {
        guard (try? await api.fetch(file, to: folder, library: library)) == nil else {
          throw ReviewError("Opted-out scheduled download ran.")
        }
      }
      try await api.fetch(file, to: folder, library: library)
      guard try Data(contentsOf: folder.appendingPathComponent(name)) == bytes else {
        throw ReviewError("Manual index failed to recover.")
      }
      for raw in ["https://oauth2.googleapis.com/upload/drive/v3/files?uploadType=resumable&upload_id=fixture",
                  DriveTransfers.createEndpoint, DriveTransfers.createEndpoint + "&upload_id=a&upload_id=b"] {
        guard !DriveTransfers.resumable(URL(string:raw)!) else { throw ReviewError("Unbound upload URL.") }
      }
      let event = folder.appendingPathComponent("event-background.json")
      try bytes.write(to: event)
      try await api.send(event, known: [:], library: library)
      guard (try? await api.send(event, known: [:], library: library)) == nil,
            DriveTransfers.requested, !DriveTransfers.$visiblePoll.withValue(true, operation: { DriveTransfers.requested })
      else { throw ReviewError("Stale listing or visible poll treated as a new request.") }
      let listing = try await api.list(library: library)
      try await api.send(event, known: listing, library: library)
      guard await network.creations == 1 else { throw ReviewError("Duplicate legacy upload.") }
      let endpoint = URL(string: "https://www.googleapis.com/upload/drive/v2/files/slot?uploadType=media&supportsAllDrives=true&fields=id,title,sha256Checksum,parents(id),etag")!
      var put = try api.request(endpoint)
      put.httpMethod = "PUT"
      guard (try? await transport.upload(put,file:event,library:library)) == nil
      else { throw ReviewError("Unconditional write accepted.") }
      put.setValue("exact", forHTTPHeaderField: "If-Match")
      let before = await network.updates
      guard (try? await transport.upload(put,file:event,library:library,authorize:{ throw CancellationError() })) == nil,
        await network.updates == before else { throw ReviewError("Cancelled upload sent.") }
      let conditional = put
      try await DriveTransfers.$scheduled.withValue(true) {
        guard (try? await transport.upload(conditional,file:event,library:library)) == nil
        else { throw ReviewError("Scheduled upload ignored opt-out.") }
      }
      _ = try await transport.upload(put,file:event,library:library)
      guard await network.updates == before + 1 else { throw ReviewError("Manual return lost.") }
    }

    private func checkOpeningRecovery() async throws {
      let attempt = EpisodeOpening()
      var successes = 0
      attempt.start(idle: .milliseconds(100)) { report in
        await report(.download(100))
        await report(.bytes(40))
        await report(.bytes(30))
        try await Task.sleep(for: .seconds(20))
      } ready: { successes += 1 }
      for _ in 0..<30 where attempt.received != 40 { try await Task.sleep(for: .milliseconds(10)) }
      guard attempt.loading, attempt.received == 40, attempt.total == 100 else {
        throw ReviewError("Episode progress missing or reversed.")
      }
      for _ in 0..<50 where attempt.loading { try await Task.sleep(for: .milliseconds(50)) }
      guard !attempt.loading, attempt.problem != nil, successes == 0 else {
        throw ReviewError("Stalled download left the player loading.")
      }
      attempt.start { report in
        await report(.files)
        try? await Task.sleep(for: .seconds(10))
        await report(.download(123))
      } ready: { successes += 100 }
      for _ in 0..<50 where !attempt.label.contains("Files") { try await Task.sleep(for: .milliseconds(10)) }
      guard attempt.label.contains("Files") else { throw ReviewError("Provider did not start.") }
      attempt.cancel()
      attempt.start { report in await report(.checking) } ready: { successes += 1 }
      for _ in 0..<50 where attempt.loading { try await Task.sleep(for: .milliseconds(20)) }
      guard successes == 1, !attempt.loading, attempt.problem == nil, attempt.total == 0 else {
        throw ReviewError("A cancelled attempt took over the retry.")
      }
    }

    private func checkBackgroundAudio() async throws {
      guard let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String],
            modes.contains("fetch"), modes.contains("audio") else {
        throw ReviewError("Missing background capabilities.")
      }
      let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
      defer { try? FileManager.default.removeItem(at: url) }
      do {
        let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!
        let audio = try AVAudioFile(forWriting: url, settings: format.settings)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44100 * 8)!
        buffer.frameLength = buffer.frameCapacity
        buffer.floatChannelData![0].update(repeating: 0, count: Int(buffer.frameLength))
        try audio.write(from: buffer)
      }
      let peaks = await ReviewWaveform.peaks(url, bins: 80)
      guard !peaks.isEmpty, peaks.allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= 1 }) else {
        throw ReviewError("Couldn’t read a local waveform.")
      }
      let first = DeskStage()
      await first.install([url], kind: "audio")
      first.play()
      try await Task.sleep(for: .milliseconds(550))
      first.leaveForeground()
      let checkpoint = first.time
      try await Task.sleep(for: .milliseconds(450))
      first.tick()
      guard first.audioOnly, first.playing, first.time > checkpoint, first.time < first.duration,
            first.transport.playing, AVAudioSession.sharedInstance().category == .playback else {
        throw ReviewError("Lock interrupted first listen.")
      }
      first.moveEpisode(to: 4, resume: true)
      guard first.playing, first.time == 4 else { throw ReviewError("Seek did not preserve play.") }
      first.moveEpisode(to: -15, resume: false)
      guard !first.playing, first.time == 0 else { throw ReviewError("Rewind crossed the beginning.") }
      first.moveEpisode(to: first.duration + 15, resume: true)
      guard !first.playing, first.time == first.duration else { throw ReviewError("Forward jumped back to zero.") }
      first.moveEpisode(to: 2, resume: true)
      first.transport.request(false)
      guard !first.playing && first.time > 0 else { throw ReviewError("Remote pause lost position.") }
      first.transport.request(true)
      guard first.playing else { throw ReviewError("Remote resume failed.") }
      NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: nil,
        userInfo: [AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue])
      try await Task.sleep(for: .milliseconds(150))
      guard !first.playing else { throw ReviewError("Headphone removal kept playing.") }
      first.transport.request(true)
      let take = DeskAudition()
      take.toggle("1", url: url)
      first.close()
      first.transport.request(true)
      guard !first.playing, !first.transport.ownsSession, take.transport.ownsSession, take.playing else {
        throw ReviewError("A stale player took over the active session.")
      }
      try await Task.sleep(for: .milliseconds(400))
      take.transport.request(false)
      guard !take.playing, take.position > 0, take.completed.isEmpty else {
        throw ReviewError(take.issue ?? "Paused take incorrectly completed.")
      }
      take.transport.request(true)
      guard take.playing else { throw ReviewError("Take did not resume.") }
      NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: nil,
        userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue])
      try await Task.sleep(for: .milliseconds(150))
      guard !take.playing, take.completed.isEmpty else { throw ReviewError("Interrupted take counted.") }
      if let paused = take.player {
        take.audioPlayerDidFinishPlaying(paused, successfully: true)
        try await Task.sleep(for: .milliseconds(50))
        guard take.completed.isEmpty, !take.playing else { throw ReviewError("Paused queue advanced.") }
      }
      take.stop()
      take.transport.request(true)
      guard !take.playing else { throw ReviewError("A closed take resumed.") }
      try take.prepare("preview", url: url)
      take.seek(5)
      guard !take.playing, !take.transport.ownsSession, take.skipped, take.completed.isEmpty else {
        throw ReviewError("Opening a timeline played or certified a preview.")
      }
      take.stop()
      take.toggle("seek", url: url)
      if let playing = take.player {
        take.audioPlayerDidFinishPlaying(playing, successfully: true)
        try await Task.sleep(for: .milliseconds(50))
        guard take.playing, take.completed.isEmpty else { throw ReviewError("Stale completion after restart.") }
      }
      take.seek(7.75)
      try await Task.sleep(for: .milliseconds(950))
      guard take.completed.isEmpty, !take.playing, take.position < 1 else {
        throw ReviewError("Skipping ahead earned credit or lost the unheard section.")
      }
      take.seek(5)
      guard take.skipped else { throw ReviewError("A gap was counted as heard.") }
      take.resumeUnheard()
      guard !take.skipped, take.position < 1 else { throw ReviewError("Couldn’t return to unheard audio.") }
      take.stop()
      take.toggle("missing", url: url.appendingPathExtension("absent"))
      guard !take.playing, !take.transport.ownsSession, take.issue != nil else {
        throw ReviewError("A failed recording retained the shared session.")
      }
      let next = take.finished.sink { end in
        if end.key == "one" && end.heardInFull && take.transport.ownsSession { take.toggle("two", url: url, start: 7.5, resuming: true) }
      }
      take.toggle("one", url: url, start: 7.5, resuming: true)
      for _ in 0..<60 where !take.completed.contains("two") {
        try await Task.sleep(for: .milliseconds(100))
      }
      next.cancel()
      guard take.completed == ["one", "two"], !take.transport.ownsSession else {
        throw ReviewError("The next recording did not finish and release playback.")
      }
      var replay: Bool?
      let listener = take.finished.sink { end in
        if end.key == "one" { replay = end.heardInFull }
      }
      take.toggle("one", url: url)
      take.seek(7.5)
      for _ in 0..<60 where replay == nil { try await Task.sleep(for: .milliseconds(100)) }
      listener.cancel()
      guard replay == false, take.completed.contains("one"), !take.transport.ownsSession else {
        throw ReviewError("A partial replay must advance without earning new group credit.")
      }
    }

    private func checkOrder(_ library: String, firstRun: Bool) throws {
      let defaults = UserDefaults.standard
      let key = DeskOrder.key(library, tab: 0)
      let standard = [DeskCategory("work.due", "Due", .due), DeskCategory("work.saved", "Saved", .episodes([])),
                      DeskCategory("work.history", "Previous", .episodes([]))]
      var draft = standard
      draft.move(fromOffsets: IndexSet(integer: 2), toOffset: 0)
      let current = DeskOrder(defaults.string(forKey: key) ?? "")
      guard current.sorted(standard).map(\.id) == (firstRun ? standard : draft).map(\.id),
        defaults.object(forKey: DeskOrder.key("other", tab: 0)) == nil,
        defaults.object(forKey: DeskOrder.key(library, tab: 1)) == nil
      else { throw ReviewError("Category order lost or shared between views.") }
      if firstRun {
        let partial = DeskOrder(current.replacingVisible([standard[2], standard[0]], in: standard))
        guard partial.sorted(standard).map(\.id) == standard.reversed().map(\.id) else {
          throw ReviewError("First move changed hidden categories.")
        }
        defaults.set(current.replacingVisible(draft, in: standard), forKey: key)
      } else {
        let filtered = DeskOrder(current.replacingVisible([draft[2], draft[0]], in: standard))
        let extra = DeskCategory("work.ideas", "Ideas", .ideas)
        let expected = [draft[2], draft[1], draft[0], extra]
        guard filtered.sorted([extra] + standard).map(\.id) == expected.map(\.id)
        else { throw ReviewError("Filtered move changed hidden categories.") }
        defaults.set("", forKey: key)
        guard DeskOrder(defaults.string(forKey: key)!).sorted(standard).map(\.id) == standard.map(\.id)
        else { throw ReviewError("Default order was not restored.") }
      }
    }

    // Exercise the same exact manifest, saved event and receipt across the
    // overview, episode destination and production row, including at relaunch.
    private func checkNextStep(_ parent: DeskItem, _ expected: DeskActivity.Display,
                               target: DeskItem, status: String? = nil) throws {
      let now = Date(timeIntervalSince1970: 80)
      guard let doc, let next = nextStep(for: parent, at: now),
            next.lane == expected, next.target == target,
            !next.status.isEmpty, !next.detail.isEmpty,
            status == nil || next.status == status,
            productionPhase(parent, at: now) == expected,
            let summary = waitingSummary(doc, [parent], [parent.id: expected]),
            summary.lane == expected, summary.status == next.status
      else { throw ReviewError("Episode and production row disagree on \(parent.id) · \(expected.rawValue).") }
      let home = DeskHome(desk: self) { _ in }
      let scope = DeskScope(parent)
      let work = home.overviews(doc, workOnly: true, filtered: false).filter { $0.id == scope }
      let browse = home.overviews(doc, workOnly: false, filtered: false).filter { $0.id == scope }
      let shared = target.isCheckpoint && DeskScope(target) != scope
      guard work.count == (shared ? 0 : 1), browse.count == 1,
            (work + browse).allSatisfy({ row in
              row.episode.title == parent.title && row.status == next.status &&
                row.lane == expected && row.focus?.target == target && row.focus?.lane == expected &&
                row.focus?.status == next.status && row.focus?.detail == next.detail
            })
      else { throw ReviewError("My Work and Browse do not point to the same task for \(parent.id).") }
      let group = browse[0].episode
      let featured = representedItems(group, focus: browse[0].focus, at: now)
      let remaining = group.contents(requests: doc.requests, assigned: [target.id],
        author: Self.author, excluding: featured) { _ in false }
      guard featured == Set([parent.id, target.id]), remaining.reviews.isEmpty,
            remaining.production.isEmpty, remaining.submissions.isEmpty
      else { throw ReviewError("A featured review left a second prompt in the episode.") }
    }

    private func checkStageNavigation(_ base: DeskManifest, _ stage: DeskItem, _ vote: DeskEvent) throws {
      let savedDoc = doc, savedEvents = notes
      defer { doc = savedDoc; notes = savedEvents }
      func row(_ id: String, _ title: String) -> DeskItem {
        DeskItem(id: id, subject: id, title: title, kind: "direction",
          show: stage.show, season: stage.season, episode: stage.episode, details: "", revision: stage.revision,
          refs: [], blocks: stage.blocks, questions: nil, decisionMode: nil, media: [], reviewAccess: nil)
      }
      let note = row("000-notes", "Revision notes")
      let parent = row("current-level", "The Windmill")
      let old = "Open the current review."
      let receipt = file("receipt-" + vote.id + ".json")
      let bytes = try Data(contentsOf: file("event-" + vote.id + ".json"))
      let hash = DeskStore.hash(bytes)
      func fixture(_ result: ApplicationResult.State? = nil, retired: Bool = false) throws -> DeskManifest {
        var index = DeskManifest(administration: base.administration,
          producerStages: retired ? nil : base.producerStages,
          work: [.init(item: note.id, label: note.title, state: .library),
                 .init(item: parent.id, label: old, state: .waiting),
                 .init(item: stage.id, label: stage.title, state: retired ? .history : .action)],
          acknowledgments: result == nil ? nil : [vote.id: hash], processingDevices: base.processingDevices,
          version: 1, id: base.id, title: base.title, items: [note, parent, stage])
        index.activity = [parent.id: .init(state: .stalled, since: 1, checked: 10)]
        index.executionV1 = [parent.id: .init(revision: parent.revision, phase: retired ? .running : .review,
          next: retired ? "Checking the next map." : old, since: 1, due: 2)]
        if retired { index.productionWork = [parent.id: .init(kind: .inspect, state: .open, due: 10)] }
        if let result { index.applications = [vote.id: .init(state: result, sha256: hash)] }
        return try DeskStore.manifest(JSONEncoder().encode(index))
      }
      let first = try fixture()
      doc = first
      notes = []
      guard DeskEpisode.collect(first, []).first?.title == parent.title else {
        throw ReviewError("A note sorted ahead of the episode title.")
      }
      try checkNextStep(parent, .review, target: stage)
      notes = [try DeskStore.event(bytes, first)]
      try checkNextStep(parent, .sent, target: stage, status: decisionStatus(stage))
      let proof = DeskStore.Receipt(event: vote.id, sha256: hash)
      try DeskStore.acceptReceipt(JSONEncoder().encode(proof), id: vote.id, in: root)
      defer { try? FileManager.default.removeItem(at: receipt) }
      guard decisionStatus(stage) == "Decision received",
            nextStep(for: parent, at: Date())?.detail != old
      else { throw ReviewError("A receipt revived the obsolete review prompt.") }
      try checkNextStep(parent, .sent, target: stage, status: decisionStatus(stage))
      doc = try fixture(.pending)
      try checkNextStep(parent, .sent, target: stage)
      doc = try fixture(.held)
      try checkNextStep(parent, .sent, target: stage, status: transferStatus(vote))
      doc = try fixture(.rejected)
      try checkNextStep(parent, .review, target: stage)
      doc?.producerStages = [stage.id: []]
      guard productionPhase(parent, at: Date()) == .access,
            nextStep(for: parent, at: Date())?.target == nil
      else { throw ReviewError("The reopened decision bypassed a device restriction.") }
      doc = try fixture(.applied, retired: true)
      guard productionPhase(parent, at: Date()) == .running,
            doc?.assigned(notes, author: Self.author, rejected: rejectedDecision).isEmpty == true
      else { throw ReviewError("A retired decision displaced the current worker.") }
    }

    private func checkMixNavigation(_ base: DeskManifest, _ mix: DeskItem) throws {
      let savedDoc = doc, savedEvents = notes
      defer { doc = savedDoc; notes = savedEvents }
      notes = []
      let parent = DeskItem(id: "route", subject: "route", title: "The Bell", kind: "direction",
        show: mix.show, season: mix.season, episode: mix.episode, details: "", revision: mix.revision,
        refs: [], blocks: [.init(id: "line", text: "The bell rings.")],
        questions: nil, decisionMode: nil, media: [], reviewAccess: nil)
      let hold = ProductionWork.Kind.inspect.title
      let key = String(repeating: "d", count: 64)
      var index = DeskManifest(administration: base.administration,
        work: [.init(item: parent.id, label: hold, state: .waiting),
               .init(item: mix.id, label: mix.title, state: .action)],
        acknowledgments: nil, processingDevices: base.processingDevices,
        version: 1, id: base.id, title: base.title, items: [parent,mix])
      index.activity = [parent.id: .init(state: .stalled, since: 1, checked: 10)]
      index.productionWork = [parent.id: .init(kind: .inspect, state: .failed, due: 10, key: key)]
      index.executionV1 = [parent.id: .init(revision: parent.revision, phase: .operatorWork,
        next: hold, since: 1, due: 10)]
      index.reviewTargetsV1 = [parent.id: mix.id]
      doc = try DeskStore.manifest(JSONEncoder().encode(index))
      try checkNextStep(parent, .review, target: mix, status: mix.title)
      guard checkpointOpen(mix), doc?.assigned(notes, author: Self.author) == [mix],
            (try? requestWork(parent, key: key)) == nil, notes.isEmpty
      else { throw ReviewError("A production hold introduced a second action beside the mix review.") }
      var account = DeskCheckpoint.Answer(outcome: "changes", text: "Two bells.", independent: true,
        marks: [-1, 1000, 1100, 1700, 9999])
      guard account.normalizeMarks(duration: 2), account.marks == [1000, 1700] else {
        throw ReviewError("A restored marker escaped its recording.")
      }
      try submitCheckpoint(mix, account, played: ["Full"])
      guard let sent = checkpointEvent(mix) else { throw ReviewError("The mix review was lost.") }
      defer { try? FileManager.default.removeItem(at: file("event-" + sent.id + ".json")) }
      try checkNextStep(parent, .sent, target: mix)
      guard !checkpointOpen(mix), (try? requestWork(parent, key: key)) == nil, notes.count == 1
      else { throw ReviewError("A saved mix review revived the old production hold.") }
      let revision = "Sound editor to revise the mix."
      var returned = DeskManifest(administration: base.administration,
        work: [.init(item: parent.id, label: hold, state: .waiting), .init(item: mix.id, label: mix.title, state: .history)],
        acknowledgments: nil, processingDevices: base.processingDevices,
        version: 1, id: base.id, title: base.title, items: [parent,mix])
      returned.reviewTargetsV1 = index.reviewTargetsV1
      returned.executionV1 = [parent.id: .init(revision: parent.revision, phase: .operatorWork,
        next: revision, since: 1, due: 10)]
      doc = try DeskStore.manifest(JSONEncoder().encode(returned))
      guard sent.text.contains(timecode(1.7)), nextStep(for: parent, at: Date())?.detail == revision,
            productionPhase(parent, at: Date()) == .production, !checkpointOpen(mix)
      else { throw ReviewError("A returned edit hid the next production action.") }
      try checkNextStep(parent, .production, target: parent, status: revision)
      // A saved answer and a previous activity sample must not obscure the
      // current handoff or bring the answer back into the review queue.
      returned.activity = [parent.id: .init(state: .checking, since: 1, checked: 2)]
      for prefix in ["Unassigned - ", "Production blocked - "] {
        let text = prefix + String(repeating: "A", count: 150 - prefix.count)
        returned.executionV1 = [parent.id: .init(revision: parent.revision, phase: .operatorWork,
          next: text, since: 10, due: 20)]
        doc = try DeskStore.manifest(JSONEncoder().encode(returned))
        try checkNextStep(parent, .repair, target: parent, status: text)
        guard nextStep(for: parent, at: Date())?.button == "Open production details",
              !checkpointOpen(mix), notes.count == 1, doc?.assigned(notes, author: Self.author).isEmpty == true
        else { throw ReviewError("A failed handoff introduced an owner action.") }
        var timing = returned
        timing.productionWork = [parent.id: .init(kind: .mix, state: .claimed, due: 20,
          overrunCue: "C-E01-S01-001")]
        doc = try DeskStore.manifest(JSONEncoder().encode(timing))
        guard nextStep(for: parent, at: .now) == nil, productionPhase(parent, at: .now) == .stalled
        else { throw ReviewError("A closed checkpoint hid the current timing controls.") }
      }
      for phase in [ExecutionSummary.Phase.operatorWork, .verify, .reconcile, .retry] {
        let report = ExecutionSummary(revision: parent.revision, phase: phase,
          next: "The sound editor needs the replacement take.", since: 10, due: 20)
        returned.executionV1 = [parent.id: report]
        doc = try DeskStore.manifest(JSONEncoder().encode(returned))
        try checkNextStep(parent, report.display(at: Date()), target: parent, status: report.productionReport)
        guard !checkpointOpen(mix), notes.count == 1 else { throw ReviewError("A handoff reopened a decision.") }
      }
    }

    private func checkSharedBallot(_ base: DeskManifest, _ ballot: DeskItem, exception: DeskItem) throws {
      let savedDoc = doc, savedEvents = notes
      defer { doc = savedDoc; notes = savedEvents }
      notes = []
      func episode(_ number: String, _ name: String) -> DeskItem {
        DeskItem(id: number, subject: number, title: name, kind: "direction",
          show: ballot.show, season: ballot.season, episode: number, details: "",
          revision: number == ballot.episode ? ballot.revision : 3,
          refs: [], blocks: [.init(id: "line", text: "Find the key.")],
          questions: nil, decisionMode: nil, media: [], reviewAccess: nil)
      }
      let current = episode(ballot.episode, "The Key"), other = episode("E02", "The Cave")
      let quote = episode("E03", "The Ship")
      var index = DeskManifest(administration: base.administration,
        work: [current,other,quote].map { DeskRequest(item: $0.id, label: "Waiting", state: .waiting) }
          + [.init(item: ballot.id, label: ballot.title, state: .action)],
        acknowledgments: nil, processingDevices: base.processingDevices,
        version: 1, id: base.id, title: base.title, items: [current,other,quote,ballot])
      var grouped = DeskManifest(administration: base.administration, work: index.work,
        acknowledgments: nil, processingDevices: base.processingDevices,
        version: 1, id: base.id, title: base.title, items: [current,other,quote,exception])
      grouped.reviewTargetsV1 = [current.id: exception.id]
      grouped.groupedReviewTargetsV1 = [other.id: exception.id]
      doc = try DeskStore.manifest(JSONEncoder().encode(grouped))
      try checkNextStep(current, .review, target: exception)
      try checkNextStep(other, .review, target: exception)
      guard doc?.assigned(notes, author: Self.author) == [exception],
        DeskCheckpoint(exception)?.response(.init(outcome: "verify"), played: []) == nil,
        DeskCheckpoint(exception)?.response(.init(outcome: "verify", text: "Keep the ending."), played: [])?.anchor ==
          ["checkpointV1": exception.id, "outcome": "verify"]
      else { throw ReviewError("Shared proposal changed decision scope.") }
      // The primary episode may advance before a companion. Keep the
      // actionable shared checkpoint reachable without a second request.
      var advanced = DeskManifest(administration: base.administration,
        work: [.init(item: current.id, label: "Done", state: .history),
          .init(item: other.id, label: "Waiting", state: .waiting),
          .init(item: exception.id, label: exception.title, state: .action)],
        acknowledgments: nil, processingDevices: base.processingDevices,
        version: 1, id: base.id, title: base.title, items: [current, other, exception])
      advanced.reviewTargetsV1 = grouped.reviewTargetsV1
      advanced.groupedReviewTargetsV1 = grouped.groupedReviewTargetsV1
      advanced.productionWork = [other.id: .init(kind: .casting, state: .overdue, due: 10,
        key: exception.id, found: 0, unmatched: 2)]
      doc = try DeskStore.manifest(JSONEncoder().encode(advanced))
      try checkNextStep(other, .review, target: exception)
      guard doc?.reviewTarget(current) == nil, (try? requestWork(other, key: exception.id)) == nil
      else { throw ReviewError("Archived episode reopened or duplicate work requested.") }
      advanced.reviewTargetsV1 = nil
      doc = try DeskStore.manifest(JSONEncoder().encode(advanced))
      try checkNextStep(other, .review, target: exception)
      guard doc?.assigned(notes, author: Self.author) == [exception] else {
        throw ReviewError("Shared proposal lost its assignment.")
      }
      let latest = DeskItem(id: "updated", subject: other.subject, title: other.title, kind: "direction",
        show: other.show, season: other.season, episode: other.episode, details: "",
        revision: other.revision + 1, refs: [], blocks: other.blocks,
        questions: nil, decisionMode: nil, media: [], reviewAccess: nil)
      var stale = DeskManifest(work: advanced.work, acknowledgments: nil, version: 1, id: base.id,
        title: base.title, items: [other, latest, exception])
      stale.groupedReviewTargetsV1 = advanced.groupedReviewTargetsV1
      guard stale.reviewTarget(other) == nil else { throw ReviewError("Superseded companion accepted.") }
      grouped.groupedReviewTargetsV1 = [other.id: "removed"]
      doc = try DeskStore.manifest(JSONEncoder().encode(grouped))
      guard doc?.reviewTarget(other) == nil else { throw ReviewError("Missing companion card accepted.") }
      index.productionWork = [quote.id: .init(kind: .archive, state: .queued, due: 10,
        key: ballot.id, openedAt: 1, requestedAt: 2)]
      doc = try DeskStore.manifest(JSONEncoder().encode(index))
      try checkNextStep(quote, .queued, target: quote, status: "Checking earlier recordings")
      for (phase, lane) in [(ExecutionSummary.Phase.queued, DeskActivity.Display.queued), (.running, .running)] {
        let update = phase == .queued ? "Playback queued." : "Playback assembly started."
        doc?.executionV1 = [quote.id: .init(revision: quote.revision, phase: phase, next: update, since: 1, due: 10)]
        try checkNextStep(quote, lane, target: quote, status: update)
      }
      let ticket = ProductionWork(kind: .casting, state: .overdue, due: 10, key: ballot.id, found: 0, unmatched: 2)
      index.productionWork = [current.id: ticket, other.id: ticket,
        quote.id: .init(kind: .archive, state: .overdue, due: 10, key: ballot.id, found: 0, unmatched: 2)]
      index.executionV1 = [quote.id: .init(revision: quote.revision, phase: .operatorWork,
        next: "Production needs recording rates.", since: 1, due: 10)]
      doc = try DeskStore.manifest(JSONEncoder().encode(index))
      guard nextStep(for: other, at: Date())?.target != ballot
      else { throw ReviewError("An unlinked episode inferred a casting decision.") }
      let casting = "Production needs permission to use the selected voice."
      index.executionV1?[other.id] = .init(revision: other.revision, phase: .operatorWork,
        next: casting, since: 1, due: 10)
      index.activity = [other.id: .init(state: .checking, since: 1, checked: 2)]
      doc = try DeskStore.manifest(JSONEncoder().encode(index))
      try checkNextStep(other, .production, target: other, status: casting)
      guard nextStep(for: other, at: Date())?.detail == casting else {
        throw ReviewError("The inventory check hid the current casting dependency.")
      }
      let blocked = "Production blocked - Voice references need repair."
      index.executionV1?[other.id] = .init(revision: other.revision, phase: .operatorWork,
        next: blocked, since: 1, due: 10)
      doc = try DeskStore.manifest(JSONEncoder().encode(index))
      try checkNextStep(other, .repair, target: other, status: blocked)
      guard (try? requestWork(other, key: ballot.id)) == nil else { throw ReviewError("Requested a blocked ticket.") }
      index.productionWork?[other.id] = .init(kind: .inspect, state: .claimed, due: 10, key: ballot.id)
      doc = try DeskStore.manifest(JSONEncoder().encode(index))
      try checkNextStep(other, .repair, target: other, status: blocked)
      guard (try? requestWork(other, key: ballot.id)) == nil else { throw ReviewError("Reopened a claimed ticket.") }
      let savedRequest = DeskEvent(version: 1, library: index.id, id: UUID().uuidString,
        author: Self.author, item: other.id, action: "note", text: "Check the earlier recording.",
        revision: other.revision, parent: nil, created: 1, anchor: ["productionWorkV1": ballot.id], attachments: [])
      notes.append(savedRequest)
      try checkNextStep(other, .repair, target: other, status: blocked)
      guard nextStep(for: other, at: .now)?.detail.contains("Earlier request") == true else {
        throw ReviewError("A worker repair erased a saved request.")
      }
      notes.removeAll { $0.id == savedRequest.id }
      index.productionWork?[other.id] = ticket
      index.reviewTargetsV1 = [current.id: ballot.id, other.id: ballot.id]
      doc = try DeskStore.manifest(JSONEncoder().encode(index))
      try checkNextStep(current, .review, target: ballot)
      try checkNextStep(other, .review, target: ballot)
      try checkNextStep(quote, .production, target: quote)
      let priced = "Estimated 320 credits for 2 new lines. Production checks rights and limits. No order placed."
      for detail in [priced, "Production is waiting for provider rates. No budget approval is due."] {
        index.executionV1 = [quote.id: .init(revision: quote.revision, phase: .operatorWork,
          next: detail, since: 1, due: 10)]
        doc = try DeskStore.manifest(JSONEncoder().encode(index))
        try checkNextStep(quote, .production, target: quote)
        guard let next = nextStep(for: quote, at: Date()), next.status == detail, next.detail == detail
        else { throw ReviewError("Missing takes overrode the current recording estimate.") }
      }
      guard doc?.assigned(notes, author: Self.author) == [ballot] else {
        throw ReviewError("One shared ballot created duplicate decisions.")
      }
      let answer = DeskCheckpoint.Answer(outcome: "verify", picks: ["role":"B2"])
      let url = file("test-draft-\(UUID().uuidString).json")
      defer { try? FileManager.default.removeItem(at: url) }
      var saved = answer
      saved.independent = true
      let corrupt = Data("broken".utf8)
      try corrupt.write(to: url)
      let backup = try DeskCheckpoint.Answer.preserveUnreadable(at: url)
      defer { try? FileManager.default.removeItem(at: backup) }
      guard try DeskStore.bytes(backup) == corrupt else { throw ReviewError("Unreadable draft lost.") }
      try saved.save(to: url)
      guard (try? DeskCheckpoint.Answer.preserveUnreadable(at: url)) == nil else {
        throw ReviewError("Valid draft was discarded.")
      }
      let restored = try JSONDecoder().decode(DeskCheckpoint.Answer.self, from: DeskStore.bytes(url))
      guard restored == answer, DeskCheckpoint(ballot)?.response(restored, played: []) == nil else {
        throw ReviewError("A draft lost choices or restored approval.")
      }
      try submitCheckpoint(ballot, answer, played: ["role-B2"])
      guard let event = checkpointEvent(ballot) else { throw ReviewError("Lost the shared ballot.") }
      defer { try? FileManager.default.removeItem(at: file("event-" + event.id + ".json")) }
      try checkNextStep(current, .sent, target: ballot)
      try checkNextStep(other, .sent, target: ballot)
      guard !checkpointOpen(ballot) else { throw ReviewError("Second parent reopened a saved choice.") }
      index.reviewTargetsV1 = [other.id: "absent"]
      guard (try? DeskStore.manifest(JSONEncoder().encode(index))) == nil
      else { throw ReviewError("Missing review destination accepted.") }
    }

    private func checkRemovals() throws {
      let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      let local = dir.appendingPathComponent("cache"), shared = dir.appendingPathComponent("shared")
      try LocalReviews.ensureDirectory(shared)
      defer { try? FileManager.default.removeItem(at: dir) }
      func row(_ id: String, _ title: String) -> DeskItem {
        DeskItem(id: id, subject: id, title: title, kind: "direction", show: "Show", season: "", episode: "E01",
          details: "", revision: 1, refs: [], blocks: [.init(id: "line", text: "Hello")], questions: nil,
          decisionMode: nil, media: [], reviewAccess: nil)
      }
      let cut = row("cut", "Temporary review"), keep = row("keep", "Original")
      func publish(_ rows: [DeskItem], at report: Int) throws -> DeskManifest {
        let snapshot = DeskManifest(work: rows.map { .init(item: $0.id, label: $0.title, state: .library) },
          acknowledgments: nil, reported: report, version: 1, id: "editions", title: "Library", items: rows)
        try JSONEncoder().encode(snapshot).write(to: shared.appendingPathComponent("production.json"))
        return try DeskStore.refresh(shared, local: local, expected: "editions")
      }
      _ = try publish([cut, keep], at: 10)
      for item in [cut, keep] {
        let event = DeskEvent(version: 1, library: "editions", id: item.id, author: Self.author, item: item.id,
          action: "note", text: "Check", revision: 1, parent: nil, created: 1, anchor: [:], attachments: [])
        try JSONEncoder().encode(event).write(to: local.appendingPathComponent("event-" + item.id + ".json"))
      }
      for (id, parent) in [("reply","cut"), ("follow","reply")] {
        let event = DeskEvent(version: 1, library: "editions", id: id, author: Self.author, item: keep.id,
          action: "reply", text: "Follow up", revision: 1, parent: parent, created: 2, anchor: [:], attachments: [])
        try JSONEncoder().encode(event).write(to: local.appendingPathComponent("event-" + id + ".json"))
      }
      try Data("truncated".utf8).write(to: local.appendingPathComponent("event-broken.json"))
      guard (try? publish([keep], at: 9)) == nil,
            (try? publish([row("keep","Changed")], at: 11)) == nil
      else { throw ReviewError("An older or rewritten index was accepted.") }
      let latest = try publish([keep], at: 11)
      let active = try DeskStore.events(local, latest)
      let held = try DeskStore.events(local, latest, removed: true)
      guard active.map(\.id) == ["keep"], Set(held.map(\.id)) == ["cut","reply","follow"],
            try DeskStore.feedbackGroups(local, latest).damaged == ["event-broken.json"],
            (try? publish([keep], at: 9)) == nil,
            !FileManager.default.fileExists(atPath: shared.appendingPathComponent("event-cut.json").path),
            FileManager.default.fileExists(atPath: shared.appendingPathComponent("event-keep.json").path),
            (try? publish([cut, keep], at: 10)) == nil,
            (try? publish([row("cut","Other"),keep], at: 12)) == nil else {
        throw ReviewError("Withdrawal blocked a current note, lost feedback or allowed ID reuse.")
      }
      let fresh = try publish([keep, row("new", "New review")], at: 13)
      var hidden = DeskManifest(work: [], acknowledgments: nil, version: 1, id: fresh.id,
        title: fresh.title, items: [keep, cut])
      hidden.withdrawnMediaV1 = [cut.id]
      guard try DeskStore.manifest(JSONEncoder().encode(hidden)).visibleItems == [keep],
        DeskEpisode.collect(hidden, []).flatMap(\.all) == [keep] else {
        throw ReviewError("Withdrawn media still appeared in history.")
      }
    }

    private func checkCheckpoints(_ base: DeskManifest) throws {
      try checkRemovals()
      let savedDoc = doc, savedNotes = notes
      defer { doc = savedDoc; notes = savedNotes }
      let key = String(repeating: "a", count: 64)
      func item(_ type: String, _ ids: [String], _ labels: [String] = []) -> DeskItem {
        let suffix = type == "cuts" ? ".png" : ".wav"
        return DeskItem(id: key, subject: key, title: "Review", kind: "direction",
          show: "Example", season: "", episode: "E01", details: "Review this edition.", revision: 1,
          refs: [], blocks: [.init(id: "checkpointV1", text: type)] + ids.map {
            DeskItem.Block(id: $0, text: $0 == "c002" ? "Focus on the doorway." : "A bell rings.")
          }, questions: nil, decisionMode: nil, media: labels.map { .init(file: key + suffix, label: $0) },
          reviewAccess: nil)
      }
      let labels = ["c001-left", "c001-right", "c002-left", "c002-right"]
      let reading = item("reading", ["line"])
      guard let cuts = DeskCheckpoint(item("cuts", ["c001", "c002"], labels)),
        let cast = DeskCheckpoint(item("cast", ["role"], ["role-A1", "role-B2"])),
        let mix = DeskCheckpoint(item("mix", [], ["Full"])),
        let edits = DeskCheckpoint(item("mix", ["m001"], ["Full"])),
        let story = DeskCheckpoint(reading), let exception = DeskCheckpoint(item("exception", ["issue"])),
        DeskCheckpoint(item("cuts", ["c001"], ["c001-left", "c001-left"])) == nil,
        DeskCheckpoint(item("cast", ["role"], ["other-B2"])) == nil,
        DeskCheckpoint(item("mix", ["outcome"], ["Full"])) == nil
      else { throw ReviewError("Invalid checkpoint mapping.") }
      try checkMixNavigation(base, mix.item)
      try checkSharedBallot(base, cast.item, exception: exception.item)
      let note = "Start quietly."
      let outcomes = DeskCheckpoint.ExceptionOutcome.allCases
      guard outcomes.map(\.rawValue) == ["verify", "changes", "hold"],
        Set(outcomes.map(\.label)).count == 3, DeskCheckpoint.ExceptionOutcome(rawValue: "approve") == nil,
        exception.response(.init(outcome: "", text: note), played: []) == nil,
        exception.response(.init(outcome: "approve", text: note), played: []) == nil
      else { throw ReviewError("An exception changed or invented a choice.") }
      for choice in outcomes {
        let code = choice.rawValue
        let result = exception.response(.init(outcome: code, text: note), played: [])
        guard result?.text == note, result?.anchor == ["checkpointV1": key, "outcome": code],
          exception.response(.init(outcome: code), played: []) == nil
        else { throw ReviewError("A note overrode the explicit choice or was lost.") }
      }
      var answer = DeskCheckpoint.Answer()
      answer.viewed = ["c001", "c002"]
      guard cuts.unmarkedCuts(answer) == ["c001"] else { throw ReviewError("Batch included a focus cut.") }
      answer.picks = ["c001":"change", "c002":"hold"]
      guard cuts.unmarkedCuts(answer).isEmpty, cuts.response(answer, played: []) == nil
      else { throw ReviewError("Changed cuts lost their notes.") }
      answer.text = "The bell jumps."
      guard cuts.response(answer, played: [])?.anchor == ["checkpointV1": key, "outcome":"hold",
        "c001":"change", "c002":"hold"] else { throw ReviewError("Mixed cut outcomes lost.") }
      answer.viewed = ["c001"]
      guard cuts.response(answer, played: []) == nil else { throw ReviewError("Unseen cut accepted.") }
      answer = .init(outcome: "verify", picks: ["role":"B2"])
      guard cast.response(answer, played: ["role-A1"]) == nil,
        cast.response(answer, played: ["role-B2"])?.anchor["role"] == "B2",
        cast.response(answer, played: ["role-B2"])?.text.contains("B2") == true
      else { throw ReviewError("Cast choice lost its recording.") }
      answer.outcome = "changes"
      answer.text = "Use a softer voice."
      guard cast.response(answer, played: [])?.anchor == ["checkpointV1":key, "outcome":"changes"],
        exception.response(answer, played: [])?.text == answer.text
      else { throw ReviewError("Changes selected a sample.") }
      guard let ensemble = DeskCheckpoint(item("cast", ["lead", "guest"], ["lead-7","guest-B"])) else {
        throw ReviewError("Missing role comparison.")
      }
      try checkOlderAuditions()
      try checkCarriedVoices()
      let second = item("cast", ["vr2_r001"], ["vr2_r001-A"])
      let history = DeskArchive("fixture", stored: "", automatic: [second.id])
      let restored = DeskArchive("fixture", stored: history.toggling(second), automatic: [second.id])
      guard DeskCheckpoint(second)?.usesRounds == true, history.contains(second), !restored.contains(second)
        else { throw ReviewError("Round recognition or archive override failed.") }
      var round: [String: DeskCheckpoint.VoiceDecision] = [
        "lead": .init(select: "7", clone: true),
        "guest": .init(keep: ["B":"More space"], new: 5, direction: "Quieter")
      ]
      let heardRound: Set<String> = ["lead-7", "guest-B"]
      guard let mixed = ensemble.roundResponse(round, played: heardRound),
        mixed.anchor["outcome"] == "changes", mixed.anchor["recastV1"]?.contains("More space") == true,
        mixed.anchor["lead"] == nil, ensemble.roundResponse(round, played: ["lead-7"]) == nil else {
        throw ReviewError("Round lost a selection, a refinement or a playback requirement.")
      }
      round["guest"]?.new = 6
      guard ensemble.roundResponse(round, played: heardRound) == nil else {
        throw ReviewError("More than six voices requested.")
      }
      round["guest"] = .init(select: "B", clone: false)
      guard let final = ensemble.roundResponse(round, played: heardRound),
        final.anchor["outcome"] == "verify", final.anchor["voiceRound"] != nil,
        final.anchor["guest"] == "B", final.anchor["recastV1"] == nil else {
        throw ReviewError("Final selections opened another round.")
      }
      answer = .init(outcome: "recast", picks: ["lead":"7"], recast: ["lead":"fresh", "guest":"modify:B"])
      let revision = ensemble.response(answer, played: ["guest-B"])
      guard ensemble.response(answer, played: ["lead-7"]) == nil,
        revision?.anchor == ["checkpointV1":key, "outcome":"changes", "recastV1":#"{"guest":"modify:B","lead":"fresh"}"#],
        revision?.text.contains("new design") == true,
        revision?.text.contains("variation on B") == true
      else { throw ReviewError("Recast changed scope or bypassed playback.") }
      answer.recast = ["lead":"modify:B"]
      guard ensemble.response(answer, played: ["guest-B","lead-B"]) == nil else {
        throw ReviewError("Recast accepted another role’s sample.")
      }
      answer.recast = ["guest":"fresh"]
      guard ensemble.response(answer, played: [])?.anchor["recastV1"] == #"{"guest":"fresh"}"#
      else { throw ReviewError("Recast affected an unselected role.") }
      answer.recast = [:]
      guard ensemble.response(answer, played: []) == nil else { throw ReviewError("Empty recast accepted.") }
      answer = .init(outcome: "verify", text: "The bell rings twice.")
      guard mix.response(answer, played: ["Full"]) == nil, story.response(answer, played: []) == nil
      else { throw ReviewError("Independent account missing.") }
      answer.picks = ["m001":"checked"]
      guard edits.response(answer, played: []) == nil,
        edits.response(answer, played: ["Full"])?.anchor == ["checkpointV1":key, "outcome":"verify", "m001":"checked"]
      else { throw ReviewError("Incomplete mix review.") }
      answer.independent = true
      answer.picks = [:]
      guard mix.response(answer, played: []) == nil,
        mix.response(answer, played: ["Full"])?.anchor["independent"] == "yes"
      else { throw ReviewError("Playback missing.") }

      func load(_ state: DeskRequest.State) throws -> DeskManifest {
        let index = DeskManifest(administration: base.administration,
          work: [.init(item: key, label: "Review", state: state)], acknowledgments: nil,
          processingDevices: base.processingDevices, version: 1, id: base.id, title: base.title, items: [reading])
        return try DeskStore.manifest(JSONEncoder().encode(index))
      }
      doc = try load(.history)
      guard (try? submitCheckpoint(reading, answer, played: [])) == nil else { throw ReviewError("Archived review accepted.") }
      doc = try load(.action)
      doc?.processingDevices = []
      guard (try? submitCheckpoint(reading, answer, played: [])) == nil else { throw ReviewError("Unpaired review accepted.") }
      doc = try load(.action)
      doc?.administration = nil
      guard (try? submitCheckpoint(reading, answer, played: [])) == nil else { throw ReviewError("Owner missing.") }
      let current = try load(.action)
      doc = current
      guard (try? add(reading, action: "decision", text: "Pass", anchor: [:])) == nil,
        (try? add(reading, action: "note", text: "Pass", anchor: ["checkpointV1":key])) == nil
      else { throw ReviewError("Ordinary action bypassed review.") }
      try submitCheckpoint(reading, answer, played: [])
      guard let event = checkpointEvent(reading) else { throw ReviewError("Review not saved.") }
      let url = file("event-" + event.id + ".json")
      defer { try? FileManager.default.removeItem(at: url) }
      notes = [try DeskStore.event(Data(contentsOf: url), current)]
      guard notes[0].action == "note", notes[0].text == answer.text,
        notes[0].anchor == ["checkpointV1":key, "outcome":"verify", "independent":"yes"],
        checkpointEvent(reading)?.id == event.id, (try? submitCheckpoint(reading, answer, played: [])) == nil
      else { throw ReviewError("A saved review changed or was repeated after reopening.") }
    }

    private func checkSoundNotes(_ parent: DeskItem) throws {
      guard let original = doc else { throw ReviewError("Missing library.") }
      let before = notes
      defer { doc = original; notes = before }
      let media = (1...3).map { DeskItem.Media(file: String(repeating: String($0), count: 64) + ".wav", label: "Sound \($0)") }
      let row = DeskItem(id: "sound-form", subject: "sound-form", title: "Listen to these clips", kind: "audio",
        show: parent.show, season: parent.season, episode: parent.episode, details: "", revision: parent.revision,
        refs: [parent.id], blocks: ["soundNotesV1","bell","room"].map { .init(id: $0, text: "Is it clear?") },
        questions: nil, decisionMode: nil, media: media, reviewAccess: nil)
      func edition(_ state: DeskRequest.State) -> DeskManifest {
        var manifest = DeskManifest(work: [.init(item: parent.id, label: "Waiting", state: .waiting),
          .init(item: row.id, label: "Review", state: state)], acknowledgments: nil,
          version: 1, id: original.id, title: original.title, items: [parent, row])
        manifest.processingDevices = original.processingDevices
        manifest.steps = [parent.id: DeskStep(kind: .inspect, key: String(repeating: "a", count: 64), claims: nil, checked: 10, ok: true)]
        return manifest
      }
      doc = edition(.action)
      doc?.productionWork = [parent.id: .init(kind: .archive, state: .queued, due: 10,
        key: row.id, openedAt: 1, requestedAt: 2)]
      try checkNextStep(parent, .review, target: row)
      let url = soundDraft(row)
      defer { try? FileManager.default.removeItem(at: url) }
      var draft = SoundChoices()
      draft.picks[media[0].file] = .keep
      try draft.save(url)
      guard currentSoundReview(row), try SoundChoices.load(url) == draft, !draft.ready(row),
        (try? submitSound(row, draft)) == nil else { throw ReviewError("Invalid partial sound review.") }
      draft.picks[media[1].file] = .change
      draft.picks[media[2].file] = .keep
      try draft.save(url)
      doc?.processingDevices = []
      guard !canReviewSound(row), (try? submitSound(row, draft)) == nil, try SoundChoices.load(url) == draft
      else { throw ReviewError("Revoked access submitted sound choices or lost a draft.") }
      doc = edition(.history)
      guard (try? submitSound(row, draft)) == nil else { throw ReviewError("Stale review accepted.") }
      doc = edition(.action)
      try submitSound(row, draft)
      guard let event = soundEvent(row), let raw = event.anchor["response"],
        try JSONDecoder().decode(SoundChoices.self, from: Data(raw.utf8)) == draft,
        (try? submitSound(row, draft)) == nil, !FileManager.default.fileExists(atPath: url.path)
      else { throw ReviewError("Sound choices lost or duplicated.") }
      try FileManager.default.removeItem(at: file("event-" + event.id + ".json"))
    }

    private func checkListenSave(_ item: DeskItem, _ offer: AudioDeskOffer, _ changed: AudioDeskOffer) throws {
      let before = notes
      guard (try? saveListeningNote(item, offer: offer, text: " ", firstTime: false)) == nil,
        (try? saveListeningNote(item, offer: changed, text: "Wrong mix", firstTime: true)) == nil else {
        throw ReviewError("Empty or stale listen saved.")
      }
      try saveListeningNote(item, offer: offer, text: "At the bell", firstTime: false)
      guard notes.first?.anchor["firstTime"] == "no" else { throw ReviewError("Ordinary note certified.") }
      try saveListeningNote(item, offer: offer, text: "", firstTime: true)
      guard notes.first?.anchor["mix"] == offer.sha256, notes.first?.anchor["firstTime"] == "independent-first-listen",
        !audioSubmitted(item, token: offer.token),
        (try? saveListeningNote(item, offer: offer, text: "", firstTime: true)) == nil else {
        throw ReviewError("First-time report consumed a verdict or duplicated a note.")
      }
      for event in notes.prefix(2) { try FileManager.default.removeItem(at: file("event-" + event.id + ".json")) }
      notes = before
      let binding = ListenDraft.key(item, offer)
      var short = ListenDraft(binding: binding, slot: UUID())
      short.ratings = ["clarity":""]
      short.reviewerID = " "
      guard !short.hasWriting else { throw ReviewError("Blank choices obscured saved reviews.") }
      short.ratings = ["clarity":"clear", "enjoyment":"liked", "quality":"great", "suitability":"yes"]
      short.reviewerID = "Birch"
      try short.persist(root)
      guard (try? submitEpisode(item, offer: offer, draft: short, confirmed: true)) == nil else {
        throw ReviewError("Incomplete review accepted.")
      }
      short.ratings?["recommendation"] = "as-is"
      try short.persist(root)
      guard try ListenDraft.load(root, binding, slot: short.slot) == short,
        (try? submitEpisode(item, offer: changed, draft: short, confirmed: true)) == nil,
        (try? submitEpisode(item, offer: offer, draft: short, confirmed: false)) == nil else {
        throw ReviewError("Stale or unsigned review accepted.")
      }
      var annotated = short
      annotated.note = "Music was clear."
      annotated.moments = [.init(frame: offer.frames - 1, text: "Last bell")]
      let example = try EpisodeResponse(annotated, offer: offer, confirmed: true)
      annotated.moments = [.init(frame: offer.frames, text: "Last bell")]
      guard example.review.feedback == "Music was clear.", example.review.moments.first?.text == "Last bell",
        (try? EpisodeResponse(annotated, offer: offer, confirmed: true)) == nil else {
        throw ReviewError("Optional notes changed or accepted an invalid time.")
      }
      short.answers = ["heard":"A private detailed draft"]
      try short.persist(root)
      try submitEpisode(item, offer: offer, draft: short, confirmed: true)
      guard let event = audioEvent(item, token: offer.token), let value = event.anchor["response"],
        let raw = try JSONDecoder().decode([String:String].self, from: Data(value.utf8))["$episodeV1"],
        let result = try? JSONDecoder().decode(EpisodeResponse.self, from: Data(raw.utf8)),
        result.mix == offer.sha256, result.review.feedback.isEmpty, result.review.moments.isEmpty,
        result.review.choices == short.ratings, result.review.independent,
        (try? submitEpisode(item, offer: offer, draft: short, confirmed: true)) == nil
      else { throw ReviewError("Short review lost answers or allowed a duplicate.") }
      guard try ListenDraft.saved(root, binding).isEmpty,
        let index = doc, try DeskStore.events(root, index).contains(where: { $0.id == event.id }) else {
        throw ReviewError("Submitted answers reappeared as a draft or the outbox lost the event.")
      }
      try FileManager.default.removeItem(at: file("event-" + event.id + ".json"))
      notes = before
      var draft = ListenDraft(binding: binding)
      draft.answers = ["retelling":"A turn", "heard":"At the bell", "score":"2"]
      draft.position = 0.5
      draft.page = 2
      try draft.persist(root)
      guard try ListenDraft.load(root, binding) == draft,
        (try? draft.payload(item, offer)) == nil else { throw ReviewError("Incomplete listen sent.") }
      draft.complete = true
      guard (try? draft.payload(item, offer)) == nil else { throw ReviewError("Missing question bypassed.") }
      draft.answers["clue"] = "The sound"
      draft.moments = [.init(frame: offer.frames, text: "Wrong frame")]
      guard (try? draft.payload(item, offer)) == nil else { throw ReviewError("Out of range note sent.") }
      draft.moments = [.init(frame: 0, text: "Start"), .init(frame: offer.frames - 1, text: "Quiet ending")]
      try draft.persist(root)
      let restored = try ListenDraft.load(root, binding)
      var other = ListenDraft(binding: binding, slot: UUID())
      other.note = "Another writer"
      try other.persist(root)
      guard try ListenDraft.saved(root, binding).count == 2, try ListenDraft.load(root, binding) == restored,
            try ListenDraft.load(root, binding, slot: other.slot) == other else {
        throw ReviewError("Another listener replaced a private draft.")
      }
      let fields = try restored.payload(item, offer)
      guard restored == draft, fields["$moments"]?.contains("Quiet ending") == true,
        fields["$playback"] == offer.sha256, fields["clue"] == "The sound",
        fields["reviewer"] == nil, fields["confirmed"] == nil, fields["frame"] == nil,
        (try? restored.payload(item, changed)) == nil,
        try ListenDraft.load(root, ListenDraft.key(item, changed)).answers.isEmpty
      else { throw ReviewError("First listen changed identity or cut.") }
      draft.complete = false
      try draft.persist(root)
      guard (try? draft.payload(item, offer)) == nil,
        try draft.payload(item, offer, forConfirmation: true) == fields
      else { throw ReviewError("Seeking changed the explicit review path.") }
      let details = ["reviewer":"Listener", "confirmed":"complete-first-listen", "frame":"0",
                     "evidence":"A bell", "setup":"0", "action":"edit", "correction":"Pause"]
      guard (try? confirmListen(item, offer: offer, original: "fresh", answers: fields, fields: [:])) == nil,
        (try? confirmListen(item, offer: offer, original: "fresh", answers: fields,
             fields: ["confirmed":"complete-first-listen"])) == nil
      else { throw ReviewError("Submitted without attestation.") }
      try confirmListen(item, offer: offer, original: "fresh", answers: fields, fields: details)
      guard let combined = audioEvent(item, token: offer.token), let raw = combined.anchor["response"],
        let body = try JSONDecoder().decode([String:String].self, from: Data(raw.utf8))["$confirmation"],
        try JSONDecoder().decode([String:[String:String]].self, from: Data(body.utf8)) == ["answers":fields, "fields":details]
      else { throw ReviewError("Combined story response lost listener evidence.") }
      try FileManager.default.removeItem(at: file("event-" + combined.id + ".json"))
      notes = before
      try restored.persist(root)
      try returnAudio(item, offer: offer, fields: fields)
      guard audioStatus(item, token: offer.token)?.contains("awaiting receipt") == true
      else { throw ReviewError("First listen was not queued.") }
    }

    private func checkListenerDetails(_ item: DeskItem, _ held: AudioDeskOffer, _ prior: DeskEvent) throws {
      let savedNotes = notes
      defer { notes = savedNotes }
      let other = "other-device"
      let fresh = ListenerDetails.key(item, held, original: "fresh", author: Self.author)
      let original = ListenerDetails.key(item, held, original: prior.id, author: Self.author)
      let foreign = ListenerDetails.key(item, held, original: "fresh", author: other)
      var details = ListenerDetails(binding: fresh)
      details.reviewer = "Reader"
      details.evidence = "Bell"
      details.seconds = "3"
      details.setup = "1"
      details.repair = "Earlier cue"
      details.kind = "voice"
      try details.persist(root)
      let bytes = try Data(contentsOf: ListenerDetails.file(root, fresh))
      guard try ListenerDetails.load(root, fresh) == details,
        try ListenerDetails.load(root, original) == ListenerDetails(binding: original),
        try ListenerDetails.load(root, foreign) == ListenerDetails(binding: foreign),
        !String(decoding: bytes, as: UTF8.self).contains("confirmed")
      else { throw ReviewError("Listener details leaked or failed to resume.") }
      func imported(_ anchor: [String:String]) -> DeskEvent {
        DeskEvent(version: 1, library: prior.library, id: prior.id, author: other,
          item: prior.item, action: "note", text: prior.text, revision: prior.revision,
          parent: nil, created: prior.created, anchor: anchor, attachments: [])
      }
      notes = [imported(prior.anchor)]
      let raw = Data((prior.anchor["response"] ?? "").utf8)
      let answers = try JSONDecoder().decode([String:String].self, from: raw)
      guard audioEvent(item, token: held.token) == nil,
        (try? confirmListen(item, offer: held, original: prior.id, answers: answers, fields: [:])) == nil
      else { throw ReviewError("Another device exposed the original listener.") }
      notes = [imported(["listenerV1": held.token]), prior]
      guard listenStatus(item, offer: held) != nil,
        (try? confirmListen(item, offer: held, original: prior.id, answers: answers, fields: [:])) == nil
      else { throw ReviewError("Another device already confirmed this listen.") }
    }

    private func checkHeldListen(_ item: DeskItem, _ original: AudioDeskOffer) throws {
      let snapshot = doc
      defer { doc = snapshot }
      var held = original
      held.outcome = "held"
      guard let prior = audioEvent(item, token: original.token),
        listenStatus(item, offer: original) != nil else { throw ReviewError("Missing original response.") }
      let key = ListenDraft.key(item, held)
      var fresh = try ListenDraft.load(root, key)
      let fields = ["reviewer":"New listener", "evidence":"A bell", "frame":"0", "confirmed":"complete-first-listen"]
      guard fresh == ListenDraft(binding: key),
        (try? confirmListen(item, offer: held, original: "fresh", answers: [:], fields: fields)) == nil
      else { throw ReviewError("First listener leaked into a new attempt.") }
      doc?.steps?[item.id]?.assignment?.mobile = held
      try checkListenerDetails(item, held, prior)
      guard listenStatus(item, offer: held) == nil,
        (try? confirmListen(item, offer: held, original: "fresh", answers: [:], fields: fields)) == nil,
        (try? confirmListen(item, offer: held, original: prior.id, answers: [:], fields: fields)) == nil
      else { throw ReviewError("Held listen blocked a new attempt or allowed incomplete answers.") }
      fresh.complete = true
      fresh.answers = ["retelling":"Different account", "heard":"A bell", "score":"3", "clue":"None"]
      try fresh.persist(root)
      let answers = try fresh.payload(item, held)
      try confirmListen(item, offer: held, original: "fresh", answers: answers, fields: fields)
      guard let sent = audioEvent(item, token: held.token, confirmation: true), sent.id != prior.id,
        sent.anchor["original"] == "fresh", listenStatus(item, offer: held) != nil,
        audioEvent(item, token: original.token)?.id == prior.id,
        try ListenDraft.load(root, ListenDraft.key(item, original)).answers["retelling"] == "A turn",
        (try? confirmListen(item, offer: held, original: "fresh", answers: answers, fields: fields)) == nil
      else { throw ReviewError("Listener confirmation repeated or replaced the original.") }
    }

    private func checkTimelineReturn() async throws {
      let folder = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: folder) }
      let movie = ProjectMedia(path: "clip.mov", url: folder.appendingPathComponent("clip.mov"), seconds: 2, rate: 24)
      let shot = TimelineShot(name: "Test", takes: [AuditionTake(label: "A", media: movie)], frames: 24)
      let timeline = EditTimeline(directory: folder, name: "Cut", rate: 24, shots: [shot], fileName: "existing.otio")
      var queue = [EditTimeline]()
      let player = TimelinePlayer(timeline)
      let view = ProjectView(p: player, opening: .constant(false), connected: true) { if let edit = $0 { queue.append(edit) } }
      view.finish(.back)
      player.project.shots[0].frames = 18
      player.dirty = true
      view.finish(.discard)
      guard queue.isEmpty, player.project.shots[0].frames == 24 else { throw ReviewError("Discard submitted.") }
      try Data("other edition".utf8).write(to: folder.appendingPathComponent("existing.otio"))
      player.project.shots[0].frames = 12
      player.dirty = true
      player.save()
      for _ in 0..<200 where player.working { try await Task.sleep(for: .milliseconds(10)) }
      view.finish(.submit)
      guard player.problem != nil, player.dirty, queue.isEmpty else { throw ReviewError("Write failure lost an edit.") }
      player.problem = nil
      player.save(newRevision: true)
      for _ in 0..<200 where player.working { try await Task.sleep(for: .milliseconds(10)) }
      view.finish(.submit)
      guard queue.count == 1, let saved = queue.first, let name = saved.fileName, name != "existing.otio",
            saved.shots[0].frames == 12, try Data(contentsOf: folder.appendingPathComponent(name)) == saved.data()
      else { throw ReviewError("Wrong committed revision queued.") }
      guard let row = doc?.items.first else { throw ReviewError("Missing test item.") }
      let target = ProductionDesk()
      target.notes = [] // The initializer restored the connected test library.
      target.busy = true
      target.doc = DeskManifest(work: nil, acknowledgments: nil, version: 1,
                                id: UUID().uuidString, title: "Offline", items: [row])
      let local = target.root
      guard let library = target.doc?.id else { throw ReviewError("Missing library.") }
      defer { target.doc = nil; try? FileManager.default.removeItem(at: local) }
      let notes = folder.appendingPathComponent(saved.feedbackFolder(0, 0, all: false))
      try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
      var note = Note(Anchor([.zero], 0))
      note.transcript = "Saved note"
      note.edited = true
      let review = Review(source: Source(path: "clip.mov", sha256: String(repeating: "1", count: 64), size_bytes: 1), notes: [note])
      try JSONEncoder().encode(review).write(to: notes.appendingPathComponent("review.json"))
      try Data().write(to: local)
      guard (try? await target.queueFeedback(saved, for: row, library: library)) == nil, target.notes.isEmpty else {
        throw ReviewError("Failed export queued a snapshot.")
      }
      try FileManager.default.removeItem(at: local)
      try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
      guard (try? await target.queueFeedback(saved, for: row, library: "other")) == nil, target.notes.isEmpty else {
        throw ReviewError("Feedback leaked across libraries.")
      }
      let previous = target.doc
      target.afterFeedbackExport = { [weak target] in target?.doc = nil }
      guard (try? await target.queueFeedback(saved, for: row, library: library)) == nil, target.notes.isEmpty else {
        throw ReviewError("Feedback queued after disconnect.")
      }
      target.afterFeedbackExport = nil
      target.doc = previous
      let targetZip = local.appendingPathComponent("test.zip")
      let damaged = local.appendingPathComponent("damaged.zip")
      let original = notes.appendingPathComponent("review.json")
      let sourceBytes = try Data(contentsOf: original)
      try Data([1]).write(to: targetZip)
      guard (try? ProductionDesk.storeFeedback(original, hash: "wrong", at: targetZip, damaged: damaged)) == nil,
            try Data(contentsOf: targetZip) == Data([1]) else { throw ReviewError("Unverified replacement.") }
      try ProductionDesk.storeFeedback(original, hash: DeskStore.hash(sourceBytes), at: targetZip, damaged: damaged)
      guard try Data(contentsOf: targetZip) == sourceBytes, try Data(contentsOf: damaged) == Data([1])
      else { throw ReviewError("Failed ZIP repair.") }
      var casting = saved
      casting.casting = CastingRound(role: "Reader", characters: [], characterShotID: nil, voices: 0,
                                    looks: nil, cues: [], poses: [], starts: [], duration: 2)
      let ballot = CastingBallot(casting)
      var voted = ballot
      voted.update(shot.takes[0].id, vote: .select, reason: "Clear")
      try voted.save(casting, replacing: ballot)
      let castView = ProjectView(p: TimelinePlayer(casting), opening: .constant(false), connected: true) {
        if let edit = $0 { queue.append(edit) }
      }
      castView.finish(.back)
      guard queue.count == 1 else { throw ReviewError("Casting dismissal sent feedback.") }
      castView.finish(.submit)
      guard queue.count == 2 else { throw ReviewError("Casting submission missing.") }
      for (index, edit) in queue.enumerated() {
        try await target.queueFeedback(edit, for: row, library: library)
        guard target.notes.count == index+1, let event = target.notes.first, event.action == "snapshot",
              let path = event.attachments.first, FileManager.default.fileExists(atPath: target.file("event-\(event.id).json").path)
        else { throw ReviewError("Wrong number of queued returns.") }
        let archive = try Archive(url: target.file(path), accessMode: .read)
        guard let entry = archive["feedback.json"] else { throw ReviewError("Missing index.") }
        var data = Data()
        _ = try archive.extract(entry) { data.append($0) }
        let payload = try JSONSerialization.jsonObject(with: data) as! OTObject
        guard (payload["takes"] as? [OTObject])?.first?["frames"] as? Int == 12,
              (payload["notes"] as? [OTObject])?.first?["note"].flatMap({ $0 as? OTObject })?["transcript"] as? String == "Saved note",
              (index == 0) == (payload["casting"] == nil)
        else { throw ReviewError("Stale edit, ballot or saved note in return.") }
        if let cast = payload["casting"] {
          guard try JSONDecoder().decode(CastingBallot.self, from: JSONSerialization.data(withJSONObject: cast)) == voted
          else { throw ReviewError("Wrong ballot in return.") }
        }
      }
    }

    private func checkSequence() throws {
      let folder = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: folder) }
      func draft(_ token: String, _ last: String?) -> TakeDraft {
        let cues = (1...93).map { n in
          AudioDeskOffer.Line(number: n, role: "Reader", text: "Line", take: n == 93 ? last : "audio", flags: 0)
        }
        let offer = AudioDeskOffer(token: token, sha256: "", lines: cues, questions: [:], frames: 0, fps: 0)
        return TakeDraft(directory: folder, itemID: "sample", revision: 1, offer: offer)
      }
      func playable() throws -> URL {
        let path = folder.appendingPathComponent(UUID().uuidString + ".wav")
        let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!
        let data = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4410)!
        data.frameLength = data.frameCapacity
        data.floatChannelData![0].update(repeating: 0, count: 4410)
        let sound = try AVAudioFile(forWriting: path, settings: format.settings)
        try sound.write(from: data)
        return path
      }
      let request = UUID()
      guard VoiceReplacement.mayStart(request, current: request, composing: true, phase: .active),
            !VoiceReplacement.mayStart(request, current: UUID(), composing: true, phase: .active),
            !VoiceReplacement.mayStart(request, current: request, composing: false, phase: .active),
            !VoiceReplacement.mayStart(request, current: request, composing: true, phase: .inactive),
            !VoiceReplacement.mayStart(request, current: request, composing: true, phase: .background)
      else { throw ReviewError("Invalid microphone request.") }
      let first = try playable()
      var current: URL? = first
      let interrupted = try playable()
      let cancelled = try playable()
      VoiceReplacement.cancel(cancelled)
      let bad = folder.appendingPathComponent("empty.m4a")
      try Data().write(to: bad)
      guard (try? VoiceReplacement.finish(bad, active: true, clip: &current)) == nil,
            (try? VoiceReplacement.finish(interrupted, active: false, clip: &current)) == nil,
            current == first, try AVAudioPlayer(contentsOf: first).duration > 0,
            [interrupted, cancelled, bad].allSatisfy({ !FileManager.default.fileExists(atPath: $0.path) })
      else { throw ReviewError("Failed retake replaced a saved clip.") }
      let good = try playable()
      try VoiceReplacement.finish(good, active: true, clip: &current)
      guard current == good, !FileManager.default.fileExists(atPath: first.path)
      else { throw ReviewError("Valid replacement was not committed.") }
      let original = draft("first", "old")
      let saved = Dictionary(uniqueKeysWithValues: (1...93).map { (String($0), "use") })
      try original.save(saved, note: "")
      let restored = try original.load()
      let reopened = restored.choices
      let changed = draft("second", "new")
      let missing = draft("third", nil)
      let refreshed = try changed.load()
      var replacements = try missing.load().choices
      replacements["93"] = "replace"
      guard reopened == saved, original.complete(reopened, generating: false),
        restored.note.isEmpty,
        TakeSequence.sections(original.offer.lines, choices: reopened, continuous: true,
                              remaining: true, current: []).isEmpty,
        refreshed.choices.count == 92, !changed.complete(refreshed.choices, generating: false),
        !missing.complete(saved, generating: false), !missing.complete(replacements, generating: true),
        missing.complete(replacements, generating: false)
      else { throw ReviewError("Saved choices must lead to submission only for current recordings.") }
      try original.save(saved, note: "Keep this take")
      guard try original.load().note == "Keep this take", try changed.load().note.isEmpty
      else { throw ReviewError("Recording note crossed offers.") }
      try Data("invalid".utf8).write(to: original.savedTakes)
      guard (try? original.load()) == nil else { throw ReviewError("Unreadable choices treated as empty.") }
      try FileManager.default.removeItem(at: original.savedTakes)
      try JSONEncoder().encode(saved).write(to: original.draft)
      guard try original.load().choices == saved else { throw ReviewError("Previous draft lost.") }
      let lines = (1...7).map { n in
        AudioDeskOffer.Line(number: n, role: "Reader", text: "Cue", take: n == 4 ? nil : "demo", flags: n == 2 ? 1 : 0)
      }
      let decisions = ["6":"replace"]
      guard TakeSequence.run(lines, from: 1, choices: decisions, continuous: true) == [1,2,3],
        TakeSequence.run(lines, from: 4, choices: decisions, continuous: true).isEmpty,
        TakeSequence.run(lines, from: 5, choices: decisions, continuous: true) == [5],
        TakeSequence.run(lines, from: 1, choices: decisions, continuous: false) == [1],
        TakeSequence.next(lines, after: 3, choices: decisions) == 5,
        TakeSequence.next(lines, after: 5, choices: decisions) == 7,
        TakeSequence.next(lines, after: 7, choices: decisions) == nil,
        TakeSequence.next(lines, after: 1, choices: decisions) == 2
      else { throw ReviewError("Unsafe recording group.") }
      func sections(_ saved: [String:String], _ enabled: Bool, onlyOpen: Bool = false,
                    current: Set<Int> = []) -> [[Int]] {
        TakeSequence.sections(lines, choices: saved, continuous: enabled, remaining: onlyOpen,
                              current: current).map { $0.lines.map(\.number) }
      }
      guard sections(decisions, true) == [[1,2,3],[4],[5],[6],[7]],
        sections(decisions, true, onlyOpen: true) == [[1,2,3],[4],[5],[7]],
        sections([:], true, current: [2,3]) == [[1],[2,3],[4],[5,6,7]],
        sections(["2":"replace"], true, current: [1,2,3]) == [[1,2,3],[4],[5,6,7]],
        sections([:], false).allSatisfy({ $0.count == 1 })
      else { throw ReviewError("Dialogue outline crossed a playback boundary.") }
      let batch = TakeSequence.group(lines, heard: [1,2,3,4,6], fits: [1,2,4,5,6,7], choices: decisions)
      var choices = decisions
      guard batch.numbers == [1,2,3], batch.warnings == [2,3],
        batch.accept(in: &choices, includingWarnings: false) == [1],
        choices == ["1":"use","6":"replace"] else { throw ReviewError("Warning or redo overwritten.") }
      choices = decisions
      guard batch.accept(in: &choices, includingWarnings: true) == [1,2,3],
        choices == ["1":"use","2":"use","3":"use","6":"replace"],
        batch.accept(in: &choices, includingWarnings: true).isEmpty,
        TakeSequence.group(lines, heard: [2], fits: [], choices: decisions).warnings == [2],
        TakeSequence.group(lines, heard: [], fits: [1,2,3], choices: decisions).numbers.isEmpty
      else { throw ReviewError("Group acceptance lost its playback scope.") }
    }
    private func checkStudioReader() throws {
      let a = String(repeating: "a", count: 64)
      func fixture(_ id: String, _ kind: String, _ blocks: [DeskItem.Block], _ refs: [String] = [],
                   _ labels: [String] = [], _ rev: Int = 1) -> DeskItem {
        DeskItem(id: id, subject: id, title: "Studio reader", kind: kind, show: "Example", season: "Shared",
          episode: "English", details: "Preview", revision: rev, refs: refs, blocks: blocks,
          questions: nil, decisionMode: nil, media: labels.enumerated().map {
            .init(file: String(repeating: String($0.offset), count: 64) + ".wav", label: $0.element)
          }, reviewAccess: nil)
      }
      let key = "vr1Reader"
      let ballot = fixture(a, "direction", [.init(id: "checkpointV1", text: "readers"),
        .init(id: key, text: "Reader")], [], [key+"-A", key+"-B", key+"-C", key+"-D"])
      let heard: Set = [key+"-A", key+"-B", key+"-C"]
      let pick = DeskCheckpoint.VoiceDecision(readers: ["A","B","C"])
      guard let form = DeskCheckpoint(ballot), form.studioReader, form.roundTitle == ballot.title,
        form.roundResponse([key: pick], played: []) == nil,
        form.roundResponse([key: pick], played: heard)?.anchor["readerRound"] != nil,
        form.roundResponse([key: .init(readers: ["A","B"])], played: heard) == nil,
        form.roundResponse([key: .init(readers: ["A","A","C"])], played: heard) == nil,
        form.roundResponse([key: .init(readers: ["A","B","D"])], played: heard) == nil,
        form.roundResponse([key: .init(select: "A", clone: true)], played: heard) == nil,
        form.roundResponse([key: .init(keep: ["A":""], new: 5, direction: "")], played: heard) != nil
      else { throw ReviewError("Shared reader ballot scope changed.") }
      let lines: [DeskItem.Block] = ["Door", "Hello", "Opens", "Hi"].enumerated().map {
        .init(id: "L" + String($0.offset), text: $0.element)
      }
      let script = fixture("script", "direction", lines)
      let marks = [DeskItem.Block(id: "scriptReadV1", text: "Reading")] +
        zip(lines, ["[-1,0]", "[0,1000]", "[-1,2100]", "[1100,3000]"]).map { .init(id: $0.0.id, text: $0.1) }
      let copy = fixture("read", "audio", marks, ["script"], ["Spoken","With scenes"])
      guard let track = ScriptRead(script, copy), track.index(0, scenes: false) == 1,
        track.index(0, scenes: true) == 0, track.index(1.11, scenes: false) == 3,
        track.start(at: "L3", scenes: false) == 1.1, track.start(at: "L3", scenes: true) == 3,
        track.start(at: "L2", scenes: false) == nil,
        track.mapped(2.3, to: false, duration: 3) == 1.1,
        track.mapped(1.3, to: true, duration: 5) > 3.19,
        ScriptRead(fixture("script", "story", lines), copy) == nil,
        ScriptRead(fixture("wrong", "direction", lines), copy) == nil,
        ScriptRead(fixture("script", "direction", lines, [], [], 2), copy) == nil,
        ScriptRead(fixture("script", "direction", lines.reversed()), copy) == nil
      else { throw ReviewError("Reading crossed a script boundary.") }
    }

    private func checkCarriedVoices() throws {
      func ballot(_ id: String, _ prompt: String, _ files: [String], name: String = "Guide",
                  episode: String = "E01", revision: Int = 1, reader: Bool = false) -> DeskItem {
        let uid = String(repeating: id, count: 64)
        let media = files.enumerated().map { i, value in
          DeskItem.Media(file: String(repeating: value, count: 64) + ".wav",
            label: prompt + "-" + String(UnicodeScalar(65+i)!))
        }
        return DeskItem(id: uid, subject: uid, title: "Comparison", kind: "direction", show: "Example",
          season: "One", episode: episode, details: "Compare", revision: revision, refs: [],
          blocks: [.init(id: "checkpointV1", text: reader ? "readers" : "cast"), .init(id: prompt, text: name)],
          questions: nil, decisionMode: nil, media: media, reviewAccess: nil)
      }
      let prior = ballot("a", "vr3_r002", ["1","2","3"])
      let key = "vr4_r001"
      let now = ballot("b", key, ["4","5","1","3","6"])
      func index(_ past: DeskItem, _ current: DeskItem, _ extra: [DeskItem] = []) -> DeskAuditionIndex {
        let all = [current, past] + extra
        var work: [String: DeskRequest] = [:]
        for item in all {
          work[item.id] = item.id == current.id ? .init(item: item.id, label: "Choose", state: .action)
            : .init(item: item.id, label: "Archived audition round", state: .history)
        }
        return DeskAuditionIndex(items: all, requests: work)
      }
      let result = index(prior, now)
      let choice: [String: DeskCheckpoint.VoiceDecision] = [key: .init(select: "D", clone: false)]
      guard let form = DeskCheckpoint(now),
        result.kept[now.id] == [key+"-C":"A", key+"-D":"C"],
        result.playOrder(form, key).map(\.code) == ["C","D","A","B","E"],
        form.roundResponse(choice, played: ["vr3_r002-C"]) == nil,
        form.roundResponse(choice, played: [key+"-D"])?.anchor[key] == "D",
        index(ballot("a","vr2_r002",["1"]), now).kept.isEmpty,
        index(ballot("a","vr3_r002",["1"], name: "Other"), now).kept.isEmpty,
        index(ballot("a","vr3_r002",["1"], episode: "E02"), now).kept.isEmpty,
        index(ballot("a","vr3_r002",["1"], revision: 2), now).kept.isEmpty,
        index(ballot("a","vr3_r002",["1","1"]), now).kept.isEmpty,
        index(prior,now,[ballot("c","vr3_r002",["3"])]).kept.isEmpty,
        index(prior,ballot("b",key,["4","5"])).kept.isEmpty
      else { throw ReviewError("Check retained takes, order and current voice codes.") }
      let readers = ballot("b","vr2Reader",["4","5","1"],revision: 2, reader: true)
      guard index(ballot("a","vr1Reader",["1","2","3"],reader: true), readers)
        .kept[readers.id] == ["vr2Reader-C":"A"] else { throw ReviewError("Reader shortlist missing.") }
    }

    private func checkOlderAuditions() throws {
      let digest = String(repeating: "b", count: 64)
      func pack(_ id: String, _ label: String = "Guide · Voice audition", _ episode: String = "E01") -> DeskItem {
        DeskItem(id: id, subject: id, title: "Same title", kind: "casting", show: "Example", season: "",
          episode: episode, details: "", revision: 1, refs: [], blocks: [], questions: nil, decisionMode: nil,
          media: [.init(file: digest + ".zip", label: label)], reviewAccess: nil)
      }
      func card(_ id: String, _ ref: String) -> DeskItem {
        DeskItem(id: id, subject: id, title: "Same title", kind: "direction", show: "Example", season: "",
          episode: "E01", details: "", revision: 1, refs: [ref],
          blocks: [.init(id: "checkpointV1", text: "cast"), .init(id: "r001", text: "Guide")],
          questions: nil, decisionMode: nil, media: [.init(file: digest + ".wav", label: "r001-A")], reviewAccess: nil)
      }
      try checkStudioReader()
      let old = String(repeating: "a", count: 64)
      let all = [pack("trial"), pack("prior"), pack("new"), pack("brief", "Guide · Character brief"),
                 pack("other", "Guide · Voice audition", "E02"), pack("pending"), card(old, "prior"), card(digest, "new")]
      var requests = [String: DeskRequest]()
      for row in all {
        requests[row.id] = DeskRequest(item: row.id, label: "Compare voices A and B", state: .library)
      }
      requests["pending"] = .init(item: "pending", label: "Compare voices A and B", state: .action)
      requests[old] = .init(item: old, label: "Prior checkpoint · See current work", state: .history)
      requests[digest] = .init(item: digest, label: "Choose", state: .action)
      let index = DeskAuditionIndex(items: all.reversed(), requests: requests)
      guard index.current["new"] == "Current voice auditions · Round 1",
            index.earlier == [old, "trial", "prior"], index.current.count == 2
      else { throw ReviewError("Wrong audition round, role or episode archived.") }
    }

    private func checkArchivedForms(_ sample: DeskManifest) throws {
      guard FeedbackLink.Pairing.normalize("  0123456789abcdef1234 ") == "0123456789ABCDEF1234",
        FeedbackLink.Pairing.normalize("untrusted") == nil
      else { throw ReviewError("Invalid pairing ID normalization.") }
      let current = sample.items[0]
      let old = DeskItem(
        id: "old", subject: "old", title: current.title, kind: current.kind,
        show: current.show, season: current.season, episode: current.episode, details: "",
        revision: current.revision, refs: [], blocks: current.blocks, questions: current.questions,
        decisionMode: nil, media: [], reviewAccess: nil)
      let history = DeskRequest(item: old.id, label: "Previous", state: .history)
      let active = DeskRequest(item: current.id, label: "Review", state: .action)
      func library(_ work: [DeskRequest]?) -> DeskManifest {
        DeskManifest(work: work, acknowledgments: nil, version: 1, id: sample.id,
          title: sample.title, items: [old, current])
      }
      let held = library([DeskRequest(item: current.id, label: "Source check", state: .waiting)])
      guard held.resumable(current.id) == nil, held.assigned([], author: "reader").isEmpty
      else { throw ReviewError("Production hold presented as reviewer work.") }
      let updated = library([history, active])
      let automatic = DeskArchive(sample.id, stored: "", automatic: [old.id])
      let restoredRound = DeskArchive(sample.id, stored: automatic.toggling(old), automatic: [old.id])
      guard automatic.contains(old), !restoredRound.contains(old) else {
        throw ReviewError("Cannot restore an automatically archived voice round.")
      }
      let stored = DeskArchive(sample.id, stored: "").toggling(old)
      let reopened = DeskArchive(sample.id, stored: stored)
      guard reopened.hidden([old, current], assigned: []) == [old],
        reopened.hidden([old], assigned: [old.id]).isEmpty,
        !reopened.contains(old.id, old.revision + 1),
        !DeskArchive(sample.id + "-other", stored: stored).contains(old),
        reopened.toggling(old).isEmpty, !stored.contains(":")
      else { throw ReviewError("Personal archive leaked or hid active work.") }
      guard library(nil).resumable(old.id) == old, !library(nil).archivedForm(old),
        updated.resumable(old.id) == nil, updated.archivedForm(old),
        updated.resumable(current.id) == current, !updated.archivedForm(current),
        updated.assigned([], author: "reader") == [current],
        library([active]).archivedForm(old), library([]).archivedForm(current)
      else { throw ReviewError("An archived decision was offered as current work.") }
      let queued = DeskEvent(
        version: 1, library: sample.id, id: "pending", author: "reader", item: old.id,
        action: "decision", text: "Earlier review", revision: old.revision, parent: nil,
        created: 1, anchor: ["decision": "pass"], attachments: [])
      let prior = try DeskStore.event(JSONEncoder().encode(queued), updated)
      let episode = DeskEpisode.collect(updated, [prior])
      guard episode.count == 1, episode[0].current == [current], episode[0].history == [old],
            episode[0].events.first?.id == prior.id, episode[0].route(note: prior.id) != episode[0].route()
      else { throw ReviewError("Earlier notes lost their original episode or revision.") }
      let focused = episode[0].route(note: prior.id)
      guard episode[0].selectedNote(focused)?.item == old.id,
            episode[0].selectedNote(episode[0].route()) == nil,
            episode[0].promoted([current.id, old.id]).isEmpty,
            episode[0].promoted([old.id, "missing"]) == [old.id],
            DeskEpisode.collect(updated, []).first?.selectedNote(focused) == nil
      else { throw ReviewError("Note selection or filtered results leaked across a refresh.") }
      func fixture(_ id: String, _ show: String, _ season: String, _ number: String) -> DeskItem {
        DeskItem(id: id, subject: id, title: "Repeat", kind: "story", show: show, season: season,
          episode: number, details: "", revision: 1, refs: [], blocks: [], questions: nil,
          decisionMode: nil, media: [], reviewAccess: nil)
      }
      let copies = [fixture("one","Show","S1","E01"),fixture("two","Show","S2","E01"),
                    fixture("three","Other","S1","E01"),fixture("shared","Show","S1",""),
                    fixture("global","","",""),fixture("four","Show","S1","E01")]
      let testLibrary = DeskManifest(work: nil, acknowledgments: nil, version: 1, id: "test", title: "Test", items: copies)
      let distinct = DeskEpisode.collect(testLibrary,[prior])
      guard Set(distinct.map { $0.route() }).count == 5, distinct.allSatisfy({ $0.events.isEmpty }),
            distinct.first(where: { $0.scope == DeskScope(copies[0]) })?.current.count == 2
      else { throw ReviewError("Episodes or shared assets crossed production boundaries.") }
      guard prior.item == old.id, updated.assigned([prior], author: "reader") == [current]
      else { throw ReviewError("Earlier feedback was applied to a replacement form.") }
    }

    private func checkInspection(_ source: DeskManifest, _ reference: DeskItem) throws {
      let row = DeskItem(id: reference.id, subject: "subject", title: "Episode", kind: "direction",
        show: "Show", season: "Season", episode: "01", details: "", revision: reference.revision,
        refs: [], blocks: reference.blocks, questions: nil, decisionMode: nil, media: [], reviewAccess: nil)
      let original = doc
      defer { doc = original }
      let note = DeskItem(id: "000-notes", subject: "other", title: "Notes", kind: "direction",
        show: row.show, season: row.season, episode: row.episode, details: "", revision: row.revision,
        refs: [], blocks: row.blocks, questions: nil, decisionMode: nil, media: [], reviewAccess: nil)
      var sample = DeskManifest(executionV1: source.executionV1,
        work: [.init(item: note.id, label: "Notes", state: .library),
               .init(item: row.id, label: "Production", state: .waiting)],
        acknowledgments: nil, version: 1, id: "sample", title: "Sample", items: [note, row])
      // A revision request can reopen a previously verified script. Use only
      // the waiting direction so another review cannot supply the active lane.
      var repair = sample
      repair.executionV1 = nil
      repair.productionWork = [row.id: .init(kind: .inspect, state: .prepared, due: 2000, dispatchStage: .revision)]
      let report = try JSONEncoder().encode([row.id: ["revision": String(row.revision), "script": "complete"]])
      repair.episodePhasesV1 = try JSONDecoder().decode(EpisodePhaseReport.self, from: report)
      let validated = try DeskStore.manifest(JSONEncoder().encode(repair))
      doc = validated
      guard let episode = DeskEpisode.collect(validated, []).first else { throw ReviewError("Missing repair.") }
      let progress = EpisodePhase.snapshot(episode, doc: validated, desk: self, due: [], at: .now)
      guard progress[.script]?.report == "complete", progress[.script]?.lanes == [.production],
        progress[.script]?.verified == false, progress[.review] == nil else {
        throw ReviewError("A current script repair was hidden by an earlier completion.")
      }
      sample.productionWork = [row.id: .init(kind: .inspect, state: .overdue, due: 11)]
      doc = try DeskStore.manifest(JSONEncoder().encode(sample))
      for lane in [DeskActivity.Display.review, .listener, .research, .stale, .stalled] {
        guard DeskOverview.waitingLane([.access, .sent, lane]) == lane,
              DeskOverview.labels(board: nil, denied: true, lane: lane) == ["Access needed"]
        else { throw ReviewError("Other tasks hid the active step or access warning.") }
      }
      let early = Date(timeIntervalSince1970: 15), late = Date(timeIntervalSince1970: 20)
      let unassigned = "Unassigned - Editing. Restore the missing worker."
      var failed = sample
      failed.executionV1 = [row.id: .init(revision: row.revision, phase: .operatorWork,
        next: unassigned, since: 10, due: 20)]
      doc = try DeskStore.manifest(JSONEncoder().encode(failed))
      guard productionPhase(row, at: early) == .repair,
            waitingSummary(failed, [row], [row.id: .repair])?.status == unassigned,
            DeskOverview.waitingLane([.running, .repair]) == .repair,
            DeskOverview.waitingLane([.repair, .review]) == .review
      else { throw ReviewError("Production repair disappeared or obscured a review.") }
      failed.productionWork = nil
      doc = try DeskStore.manifest(JSONEncoder().encode(failed))
      try checkNextStep(row, .repair, target: row, status: unassigned)
      doc = try DeskStore.manifest(JSONEncoder().encode(sample))
      guard DeskEpisode.collect(sample, []).first(where: { $0.scope == DeskScope(row) })?.title == row.title,
        inspectionStep(row)?.next == "Inspect output",
        productionPhase(row, at: early) == .checking, productionPhase(row, at: late) == .checking
      else { throw ReviewError("Lost the current inspection, title or deadline.") }
      let phases: [(ExecutionSummary.Phase, DeskActivity.Display)] = [
        (.running,.running), (.queued,.queued), (.retry,.queued), (.verify,.checking),
        (.reconcile,.checking), (.operatorWork,.production)
      ]
      for (phase, expected) in phases {
        doc?.executionV1 = [row.id: .init(revision: row.revision, phase: phase,
          next: "Inspect output", since: 10, due: 20)]
        guard productionPhase(row, at: early) == expected, productionPhase(row, at: late) == expected,
              let report = DeskOverview.inspectionText(inspectionStep(row), lane: expected),
              report.hasSuffix("Inspect output"), (phase != .retry && phase != .reconcile) || report.contains(phase.title)
        else { throw ReviewError("Wrong inspection clock.") }
        guard let doc, let focus = DeskHome(desk: self, openReview: { _ in })
          .overviews(doc, workOnly: true, filtered: false).first(where: { $0.id == DeskScope(row) })?.focus,
          focus.lane == expected, focus.lane.stepTitle.localizedCaseInsensitiveContains("production"), focus.lane.icon != DeskActivity.Display.review.icon,
          focus.status == report, focus.button == "Open production details", focus.target == row
        else { throw ReviewError("An operator instruction became a review prompt or lost its report.") }
      }
      for lane in [DeskActivity.Display.review, .listener, .research, .access, .sent] {
        guard DeskOverview.inspectionText(inspectionStep(row), lane: lane) == nil
        else { throw ReviewError("Inspection displaced another action.") }
      }
      guard let currentStep = inspectionStep(row) else { throw ReviewError("Missing inspection.") }
      var both = DeskManifest(executionV1: [row.id: currentStep, note.id: currentStep],
        work: [row,note].map { DeskRequest(item: $0.id, label: "Waiting", state: .waiting) },
        acknowledgments: nil, version: 1, id: "sample", title: "Sample", items: [note,row])
      both.productionWork = [row.id: .init(kind: .inspect, state: .open, due: 11),
                             note.id: .init(kind: .inspect, state: .open, due: 11)]
      both.executionV1?[note.id] = .init(revision: note.revision, phase: .running,
        next: "Check notes", since: 10, due: 40)
      doc = try DeskStore.manifest(JSONEncoder().encode(both))
      for other in [DeskActivity.Display.running, .sent, .review] {
        guard let summary = waitingSummary(both, [note,row], [note.id: other, row.id: productionPhase(row, at: late)])
        else { throw ReviewError("Missing waiting summary.") }
        let badge = DeskOverview.badge(board: nil, denied: true, lane: summary.lane, due: summary.due, at: late)
        if other == .review {
          guard summary.lane == .review, summary.due == nil, badge == "Access needed",
                summary.status != "Inspect output" else { throw ReviewError("Review inherited a deadline.") }
        } else {
          guard summary.lane == other, badge == "Access needed"
          else { throw ReviewError("Elapsed time displaced current work.") }
        }
      }
      doc = sample
      guard DeskEpisode.collect(both, []).first?.productionTitle == nil
      else { throw ReviewError("Ambiguous inspection parent.") }
      both.productionWork?[note.id] = .init(kind: .inspect, state: .failed, due: 11)
      guard DeskEpisode.collect(both, []).first?.productionTitle == row.title
      else { throw ReviewError("Excluded inspection replaced a current title.") }
      both.productionWork?[row.id] = nil
      guard DeskEpisode.collect(both, []).first?.productionTitle == nil
      else { throw ReviewError("Ineligible title.") }
      try checkReplacement(row)
      doc?.productionWork = [row.id: .init(kind: .mix, state: .open, due: 11)]
      guard inspectionStep(row) != nil else { throw ReviewError("Hidden production hold.") }
      doc?.productionWork?[row.id]?.key = String(repeating: "1", count: 64)
      guard inspectionStep(row) == nil else { throw ReviewError("Hidden reviewer action.") }
      let excluded: [ProductionWork] = [
        .init(kind: .inspect, state: .claimed, due: 30),
        .init(kind: .inspect, state: .overdue, due: 30, raised: 12),
        .init(kind: .inspect, state: .overdue, due: 30, openedAt: 10, acceptedAt: 12),
        .init(kind: .inspect, state: .failed, due: 30),
        .init(kind: .inspect, state: .queued, due: 30),
        .init(kind: .inspect, state: .prepared, due: 30),
        .init(kind: .mix, state: .prepared, due: 30),
        .init(kind: .inspect, state: .prepared, due: 30, dispatchStage: .verify),
        .init(kind: .inspect, state: .prepared, due: 30, dispatchStage: .editorial, dispatchCard: "card"),
        .init(kind: .scenes, state: .prepared, due: 30, shotStage: .references),
        .init(kind: .mix, state: .overdue, due: 30, overrunCue: "C-E01-S01-001")
      ]
      for ticket in excluded {
        doc?.productionWork = [row.id: ticket]
        let saved = doc?.executionV1
        doc?.executionV1 = nil
        let prior = productionPhase(row, at: early)
        doc?.executionV1 = saved
        guard inspectionStep(row) == nil, productionPhase(row, at: early) == prior
        else { throw ReviewError("Inspection masked an existing control.") }
      }
      doc?.productionWork = sample.productionWork
      doc?.artworkReviews = [row.id: ArtworkReview(key: "sample", owners: ["test"], rows: [])]
      guard inspectionStep(row) == nil else { throw ReviewError("Hidden artwork control.") }
      doc?.artworkReviews = nil
      doc?.executionV1?[row.id]?.revision += 1
      guard inspectionStep(row) == nil else { throw ReviewError("Stale inspection.") }
    }

    private func checkReplacement(_ old: DeskItem) throws {
      let next = DeskItem(id: "new", subject: old.subject, title: "New edit", kind: "direction",
        show: old.show, season: old.season, episode: old.episode, details: "", revision: old.revision + 1,
        refs: [], blocks: old.blocks, questions: nil, decisionMode: nil, media: [], reviewAccess: nil)
      let saved = DeskEvent(version: 1, library: "sample", id: "saved", author: "reader", item: old.id,
        action: "note", text: "Earlier", revision: old.revision, parent: nil, created: 1, anchor: [:], attachments: [])
      var update = DeskManifest(executionV1: [next.id: .init(revision: next.revision, phase: .operatorWork,
          next: "Check new edit", since: 25, due: 35)],
        productionWork: [next.id: .init(kind: .inspect, state: .open, due: 30)],
        work: [.init(item: old.id, label: "Prior", state: .history), .init(item: next.id, label: "New", state: .waiting)],
        acknowledgments: nil, reported: 27, version: 1, id: "sample", title: "Sample", items: [old,next])
      let validated = try DeskStore.manifest(JSONEncoder().encode(update))
      guard let group = DeskEpisode.collect(validated, [saved]).first,
        group.title == next.title, group.events.first?.item == old.id,
        validated.inspectionStep(old) == nil, let step = validated.inspectionStep(next),
        step.due == 35, validated.reported == 27,
        DeskOverview.inspectionText(step, lane: .production) == "Check new edit"
      else { throw ReviewError("Replacement handoff lost history or reused an old step.") }
      update.executionV1 = nil
      guard update.inspectionStep(next) == nil, DeskEpisode.collect(update,[saved]).first?.events.count == 1
      else { throw ReviewError("Missing progress revived the earlier handoff.") }
    }

    private func checkBoardHandoff(_ reference: DeskItem, _ priority: String) throws {
      doc?.executionV1 = [reference.id: .init(revision: reference.revision, phase: .operatorWork,
        next: "Editor to check the revised scene.", since: 1000, due: 1700)]
      guard boardHandoff(reference)?.next == "Editor to check the revised scene.",
        productionPhase(reference, at: Date(timeIntervalSince1970:1500)) == .production,
        productionPhase(reference, at: Date(timeIntervalSince1970:1800)) == .production,
        storyboardReview(reference)?.choice == .rework,
        DeskEpisode.collect(doc!, []).first(where: { $0.scope == DeskScope(reference) })?.title == reference.title
      else { throw ReviewError("Production handoff repeated the storyboard vote or used the old deadline.") }
      try requestWork(reference,key:priority)
      guard let follow = boardFollowUp(reference), follow.anchor == ["productionWorkV1":priority],
        productionPhase(reference, at: Date()) == .sent,
        (try? requestWork(reference,key:priority)) == nil,
        FileManager.default.fileExists(atPath: file("event-"+follow.id+".json").path)
      else { throw ReviewError("Follow-up was lost or duplicated.") }
      doc?.executionV1 = [reference.id: .init(revision: reference.revision, phase: .operatorWork,
        next: "Production blocked - Scene review.", since: 1000, due: 1700)]
      guard productionPhase(reference, at: .now) == .repair, boardFollowUp(reference)?.id == follow.id
      else { throw ReviewError("Board follow-up obscured a worker repair.") }
      try FileManager.default.removeItem(at: file("event-"+follow.id+".json"))
      notes.removeAll { $0.id == follow.id }
      doc?.executionV1?[reference.id]?.revision += 1
      guard boardHandoff(reference) == nil else { throw ReviewError("Stale production handoff.") }
      doc?.executionV1 = [reference.id: .init(revision: reference.revision, phase: .review,
        next: "Check the current review.", since: 1000, due: 1700)]
      guard boardHandoff(reference) == nil else { throw ReviewError("Hidden review assignment.") }
    }

    private func checkArtworkCache() throws {
      let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: folder) }
      let renderer = UIGraphicsImageRenderer(size: CGSize(width: 12, height: 8))
      func jpeg(_ color: UIColor) -> Data {
        renderer.jpegData(withCompressionQuality: 0.9) { context in
          color.setFill()
          context.fill(CGRect(x: 0, y: 0, width: 12, height: 8))
        }
      }
      let current = jpeg(.red), old = jpeg(.blue)
      let file = DeskStore.hash(current) + ".jpg"
      let version = ArtworkReview.Panel.Version(gallery: "early", file: DeskStore.hash(old) + ".jpg",
                                                shot: "a", scene: "1", number: 0, total: 1)
      let art = ArtworkReview(key: "sample", owners: ["test"], rows: [
        .init(shot: "a", scene: "1", gallery: "new", file: file, suggestion: .check, previous: [version]),
        .init(shot: "b", scene: "1", gallery: "new", file: file, suggestion: .check)])
      let picks = ["a":version.pick, "b":"replace"]
      let saved = art.draft(picks)
      try current.write(to: folder.appendingPathComponent(file))
      let target = folder.appendingPathComponent(version.file)
      for data in [nil, current, old] {
        try data?.write(to: target)
        let available = art.available(art.restore(saved), at: folder)
        guard available == (data == old ? picks : ["b":"replace"]), art.restore(saved) == picks else {
          throw ReviewError("Missing or damaged artwork changed the saved batch.")
        }
      }
      try FileManager.default.removeItem(at: folder.appendingPathComponent(file))
      guard art.available(picks, at: folder).isEmpty else { throw ReviewError("Missing latest image accepted.") }
    }

    private func checkShotLink(_ source: DeskManifest, _ parent: DeskItem, _ device: String,
                               _ grant: DeskStep, _ key: String) throws {
      let prior = doc, events = notes
      defer { doc = prior; notes = events }
      let item = DeskItem(id: "shotCard", subject: "shotCard", title: "Review", kind: "direction",
        show: parent.show, season: parent.season, episode: parent.episode, details: "", revision: parent.revision,
        refs: [], blocks: [.init(id: "line", text: "Move")], questions: [.init(id: "shots", text: "Checked?")],
        decisionMode: .stage, media: [], reviewAccess: nil)
      var ready = source.productionWork![parent.id]!
      ready.shotStage = .references
      ready.dispatchStage = .briefs
      let checks = [0,1].map { scene in
        DeskItem(id: "art\(scene)", subject: "art\(scene)", title: "Scene \(scene)", kind: "direction",
          show: parent.show, season: parent.season, episode: parent.episode, details: "", revision: parent.revision,
          refs: [parent.id,ready.preview!], blocks: [.init(id: "line", text: "Pose")], questions: nil,
          decisionMode: nil, media: (0..<(scene == 0 ? 3 : 4)).map {
            .init(file: String(repeating: String($0+scene*3), count: 64) + ".jpg", label: "Pose \($0)")
          }, reviewAccess: nil)
      }
      let panels = checks.flatMap { card in
        card.media.enumerated().map { index, media in
          ArtworkReview.Panel(shot: card.id + String(index), scene: card.id, gallery: card.id,
                              file: media.file, suggestion: .keep)
        }
      }
      let offer = ArtworkReview(key: key, owners: [device], rows: panels)
      var gallery = DeskManifest(artworkReviews: [parent.id:offer], productionWork: [parent.id: ready],
        pictureDispatch: source.pictureDispatch, administration: source.administration,
        work: (source.work ?? []) + checks.map { .init(item: $0.id, label: "Scene", state: .library) },
        acknowledgments: nil, processingDevices: [device], version: 1, id: source.id,
        title: source.title, items: source.items + checks)
      doc = try DeskStore.manifest(JSONEncoder().encode(gallery))
      doc?.executionV1 = [parent.id: .init(revision: parent.revision, phase: .operatorWork,
        next: "Check rights and staging.", since: 1000, due: 1700)]
      guard boardHandoff(parent) == nil else { throw ReviewError("Handoff hid unfinished panels.") }
      var selected = panels
      for i in selected.indices { selected[i].choice = .keep }
      doc?.artworkReviews?[parent.id] = ArtworkReview(key: key, owners: [device], rows: selected)
      guard boardHandoff(parent)?.next == "Check rights and staging." else { throw ReviewError("Missing artwork handoff.") }
      doc?.productionWork?[parent.id]?.dispatchCard = item.id
      guard boardHandoff(parent) == nil else { throw ReviewError("Handoff hid a review card.") }
      doc = gallery
      let earlier = ["original","revision"].enumerated().map { i, id in
        DeskItem(id: id, subject: id, title: id, kind: "direction", show: parent.show, season: parent.season,
          episode: parent.episode, details: "", revision: parent.revision, refs: [parent.id,ready.preview!],
          blocks: [.init(id: "line", text: "Pose")], questions: nil, decisionMode: nil,
          media: [.init(file: String(repeating: String(7+i), count: 64) + ".jpg", label: "Pose 0")] +
            Array(checks[0].media.dropFirst()), reviewAccess: nil)
      }
      var revised = panels
      revised[0].previous = earlier.enumerated().map { i, card in
        .init(gallery: card.id, file: card.media[0].file, shot: "art00", scene: "art0", number: i, total: 2)
      }
      let redraw = ArtworkReview(key: key, owners: [device], rows: revised)
      var archive = DeskManifest(artworkReviews: [parent.id:redraw], productionWork: [parent.id: ready],
        pictureDispatch: source.pictureDispatch, administration: source.administration,
        work: (gallery.work ?? []) + earlier.map { .init(item: $0.id, label: "Scene", state: .library) },
        acknowledgments: nil, processingDevices: [device], version: 1, id: source.id,
        title: source.title, items: gallery.items + earlier)
      _ = try DeskStore.manifest(JSONEncoder().encode(archive))
      for card in earlier {
        let pick = card.id + ":" + card.media[0].file
        let choices = ["art00":pick, "art12":"replace"]
        let payload = try redraw.payload(choices)
        let entries = try JSONDecoder().decode([[String]].self, from: Data(payload.utf8))
        guard entries[0] == ["art00",panels[0].file,pick], redraw.pending(entries, refused: false),
              !offer.pending([entries[0]], refused: false),
              redraw.restore(redraw.draft(choices)) == choices, offer.restore(redraw.draft(choices)) == ["art12":"replace"],
              (try? redraw.payload(["art01":pick])) == nil else { throw ReviewError("Incorrect artwork revision.") }
      }
      var duplicate = panels[0]
      duplicate.previous = earlier.enumerated().map { i, card in
        .init(gallery: card.id, file: panels[0].file, shot: "art00", scene: "art0", number: i, total: 2)
      }
      let distinct = duplicate.previous!.map(\.pick)
      guard distinct[0] != distinct[1], duplicate.summary(distinct[1]) == "Use Redraw 1",
            duplicate.summary(distinct[0]) == "Use Original", duplicate.summary("keep") == "Use latest",
            !duplicate.allows(panels[0].file) else { throw ReviewError("Repeated artwork lost its version.") }
      let list = revised[0].previous!
      for invalid in [Array(list.reversed()), Array(list.prefix(1))] {
        var bad = revised
        bad[0].previous = invalid
        archive.artworkReviews?[parent.id] = ArtworkReview(key: key, owners: [device], rows: bad)
        guard (try? DeskStore.manifest(JSONEncoder().encode(archive))) == nil else {
          throw ReviewError("Incorrect artwork history order.")
        }
      }
      try checkArtworkCache()
      revised[1].previous = revised[0].previous
      archive.artworkReviews?[parent.id] = ArtworkReview(key: key, owners: [device], rows: revised)
      guard (try? DeskStore.manifest(JSONEncoder().encode(archive))) == nil else {
        throw ReviewError("Artwork history crossed panel slots.")
      }
      var disabled = try JSONSerialization.jsonObject(with: JSONEncoder().encode(gallery)) as! [String:Any]
      var directory = disabled["administration"] as! [String:Any]
      var members = directory["members"] as! [[String:Any]]
      for n in members.indices where members[n]["id"] as? String == device { members[n]["enabled"] = false }
      directory["members"] = members
      disabled["administration"] = directory
      guard (try? DeskStore.manifest(JSONSerialization.data(withJSONObject: disabled))) == nil
      else { throw ReviewError("Disabled artwork owner accepted.") }
      let selection = try offer.payload(["art00":"keep","art12":"replace"])
      guard productionPhase(parent, at: Date()) == .review, selection.contains(panels[0].file),
            selection.contains(panels[5].file), (try? offer.payload([:])) == nil,
            (try? offer.payload(["unseen":"keep"])) == nil, (try? offer.payload(["art00":"spend"])) == nil
      else { throw ReviewError("Artwork selection scope failed.") }
      var draft = offer.draft(["art00":"keep","art12":"replace"])
      guard offer.restore(draft).count == 2 else { throw ReviewError("Rejected draft lost a choice.") }
      draft["art00"] = ["changed.jpg","keep"]
      let reply = [["art00",panels[0].file,"keep"]]
      guard offer.restore(draft) == ["art12":"replace"], offer.pending(reply, refused: false),
            !offer.pending(reply, refused: true), !offer.pending([["art00","other.jpg","keep"]], refused: false)
      else { throw ReviewError("Stale artwork or rejected reply blocked a current assignment.") }
      for outcome in [ArtworkReview.Panel.Choice.keep, .conflict] {
        var remote = panels
        remote[0].choice = outcome
        doc?.artworkReviews?[parent.id] = ArtworkReview(key: key, owners: [device], rows: remote)
        let count = notes.count
        guard (try? submitArtwork(parent, offer, picks: ["art00":"replace"])) == nil, notes.count == count
        else { throw ReviewError("Stale sheet replaced another producer’s choice.") }
      }
      doc = gallery
      gallery.processingDevices = []
      guard (try? DeskStore.manifest(JSONEncoder().encode(gallery))) == nil else {
        throw ReviewError("Artwork survived revoked processing access.")
      }
      gallery.processingDevices = [device]
      gallery.artworkReviews?[parent.id] = ArtworkReview(key: key, owners: [device], rows: panels.reversed())
      guard (try? DeskStore.manifest(JSONEncoder().encode(gallery))) == nil else {
        throw ReviewError("Artwork accepted reordered panel files.")
      }
      var work = source.productionWork![parent.id]!
      work.shotStage = .review
      work.shotCard = item.id
      work.key = nil
      let linked = DeskManifest(productionWork: [parent.id: work], pictureDispatch: source.pictureDispatch,
        administration: source.administration, producerStages: [item.id:[device]],
        work: (source.work ?? []) + [.init(item: item.id, label: "Review", state: .action)],
        acknowledgments: nil, processingDevices: [device], version: 1, id: source.id,
        title: source.title, items: source.items + [item])
      doc = try DeskStore.manifest(JSONEncoder().encode(linked))
      func phase() -> DeskActivity.Display { productionPhase(parent, at: Date()) }
      guard phase() == .review else { throw ReviewError("Shot form lost to an expired ticket.") }
      doc?.processingDevices = []
      guard phase() == .access else { throw ReviewError("Missing owner permission.") }
      doc = linked
      func event(_ item: DeskItem, _ action: String, _ anchor: [String:String]) -> DeskEvent {
        .init(version: 1, library: source.id, id: "synthetic", author: Self.author, item: item.id,
              action: action, text: "Review", revision: item.revision, parent: nil, created: 100,
              anchor: anchor, attachments: [])
      }
      notes.append(event(item,"decision",["decision":"pass","reviewed":"stage-v1"]))
      guard phase() == .sent else { throw ReviewError("Repeated saved review.") }
      for stage in ["editorial","references"] {
        var packet = try JSONSerialization.jsonObject(with: JSONEncoder().encode(linked)) as! [String:Any]
        var rows = packet["items"] as! [[String:Any]]
        rows[rows.count-1]["questions"] = [["id":stage,"text":"Plan only"]]
        packet["items"] = rows
        var task = (packet["productionWork"] as! [String:[String:Any]])[parent.id]!
        task["shotCard"] = nil
        if stage == "editorial" {
          task = ["kind":"inspect","due":1,"state":"prepared"]
          packet["pictureDispatch"] = nil
        } else { task["shotStage"] = "references" }
        task["dispatchStage"] = stage
        task["dispatchCard"] = item.id
        packet["productionWork"] = [parent.id:task]
        let wire = try JSONSerialization.data(withJSONObject: packet)
        notes = events
        doc = try DeskStore.manifest(wire)
        guard phase() == .review else { throw ReviewError("Production plan is unreachable.") }
        notes.append(event(item,"decision",["decision":"pass","reviewed":"stage-v1"]))
        doc = try DeskStore.manifest(wire)
        guard phase() == .sent else { throw ReviewError("Plan repeated after sync.") }
        doc?.processingDevices = []
        notes = events
        guard phase() == .access else { throw ReviewError("Plan offered without permission.") }
        task["key"] = key
        packet["productionWork"] = [parent.id:task]
        guard (try? DeskStore.manifest(JSONSerialization.data(withJSONObject: packet))) == nil
        else { throw ReviewError("Plan also allowed an escalation.") }
      }
      doc = linked
      doc?.productionWork = nil
      doc?.pictureDispatch = nil
      doc?.activity = [parent.id:DeskActivity(state:.stalled, since:900, checked:1000)]
      doc?.steps = [parent.id:grant]
      guard phase() == .review else { throw ReviewError("Private listening approval hidden.") }
      doc?.administration = nil
      guard phase() == .access else { throw ReviewError("Non-owner offered listening approval.") }
      doc?.administration = source.administration
      notes.append(event(parent,"note",["releaseListenV1":"prior"]))
      guard phase() == .review else { throw ReviewError("Prior approval suppressed a new copy.") }
      notes.append(event(parent,"note",["releaseListenV1":key]))
      guard phase() == .sent else { throw ReviewError("Repeated copy approval.") }
    }

    private func checkProductionSystem(_ device: String) throws {
      let original = doc
      defer { doc = original }
      func assign(owner: Bool = true, enabled: Bool = true, admin: Bool = true) {
        doc?.administration = DeskAdministration(token: "fixture", admins: admin ? [device] : [], scopes: [],
          members: [.init(id: device, user: "Tester", label: "Device", enabled: enabled,
                          owner: owner, rules: [:], research: [])], limits: [:], history: [])
      }
      for (owner, enabled, admin) in [(false, true, true), (true, false, true), (true, true, false)] {
        assign(owner: owner, enabled: enabled, admin: admin)
        guard !canSeeProductionSystem else { throw ReviewError("Production report exposed to another role.") }
      }
      assign()
      guard canSeeProductionSystem else { throw ReviewError("Missing owner production panel.") }
      doc?.processingDevices = []
      guard !canSeeProductionSystem else { throw ReviewError("Unpaired production panel.") }
      let fixture = """
        {"library":"demo","productionSystemV1":{"checked":1000,"mode":"active","lanes":[
          {"name":"Mix","tasks":[{"state":"waiting","count":3,"title":"Recordings","next":"Choose takes."}]},
          {"name":"Art","tasks":[{"state":"waiting","count":2,"title":"Sketches","next":"Check references."}]},
          {"name":"Lighting","tasks":[]}]}}
        """
      func decode(_ raw: String) throws -> ProductionReport.Snapshot {
        try JSONDecoder().decode(ProductionReport.self, from: Data(raw.utf8)).productionSystemV1
      }
      let report = try decode(fixture)
      let start = Date(timeIntervalSince1970: 1000)
      guard report.mode == .active, report.totals == [.waiting: 5], report.lanes.last?.tasks.isEmpty == true,
        report.warningChanges(after: start.addingTimeInterval(-61)) ==
          [start.addingTimeInterval(-60), start.addingTimeInterval(300)],
        report.warningChanges(after: start.addingTimeInterval(289)) == [start.addingTimeInterval(300)],
        report.warningChanges(after: start.addingTimeInterval(300)).isEmpty,
        report.warning(at: start.addingTimeInterval(299)) == nil,
        report.warning(at: start.addingTimeInterval(300)) != nil,
        report.warning(at: start.addingTimeInterval(-61)) != nil,
        try decode(fixture.replacingOccurrences(of: "waiting", with: "running")).totals == [.running: 5]
      else { throw ReviewError("Production report confused assignments, activity or freshness.") }
      // A fresh report may describe a queue with no worker pickup.
      func replacing(_ state: String) throws -> ProductionReport.Snapshot {
        try decode(fixture.replacingOccurrences(of: "waiting", with: state))
      }
      let current = report.summary(previous: false)
      let mixed = try decode(fixture.replacingOccurrences(of: "waiting", with: "repair",
        range: fixture.range(of: "waiting")))
      let runningRepair = try decode(fixture.replacingOccurrences(of: "waiting", with: "repair",
        range: fixture.range(of: "waiting")).replacingOccurrences(of: "waiting", with: "running"))
      guard runningRepair.totals == [.running: 2, .repair: 3],
        runningRepair.alert(at: start) == "Production needs repair", report.alert(at: start) == nil,
        runningRepair.alert(at: start.addingTimeInterval(301))?.contains("out of date") == true,
        runningRepair.summary(previous: false).heading == "Production needs repair",
        runningRepair.summary(previous: false).icon == ProductionReport.Status.repair.icon,
        report.summary(previous: true).detail == nil, report.returns == nil,
        mixed.totals == [.repair: 3, .waiting: 2],
        mixed.summary(previous: false).heading == "Production needs repair",
        current.heading == "Waiting on prerequisites", current.detail == "No tasks running or queued.",
        try replacing("queued").summary(previous: false).detail?.contains("no confirmed pickup") == true,
        try replacing("running").summary(previous: false).heading == "Work in progress",
        try replacing("running").summary(previous: true).heading == "Previous report · Work in progress",
        try replacing("complete").summary(previous: false).detail?.contains("Browse") == true,
        try replacing("review").summary(previous: false).detail?.contains("My Work") == true
      else { throw ReviewError("Misleading worker pickup summary.") }
      func withReturns(_ fields: String) throws -> ProductionReport.Snapshot {
        try decode(fixture.replacingOccurrences(of: #""checked":1000"#, with: #""checked":1000,"returns":{\#(fields)}"#))
      }
      let groups = try withReturns(#""prior":9,"held":2,"unverified":3"#)
      var closed = try replacing("complete")
      closed.returns = groups.returns
      guard closed.summary(previous: false).heading == "No active assignments reported",
        closed.summary(previous: true).detail == nil,
        groups.returns?.count == 14, groups.totals == report.totals,
        groups.areas(completed: false).count == 2, groups.areas(completed: true).isEmpty,
        try replacing("complete").areas(completed: false).isEmpty,
        try replacing("complete").areas(completed: true).count == 2,
        (try? withReturns(#""prior":-1,"held":0,"unverified":3"#)) == nil,
        (try? withReturns(#""prior":0,"held":1000001,"unverified":3"#)) == nil,
        (try? withReturns(#""held":0,"unverified":3"#)) == nil
      else { throw ReviewError("Saved responses were mixed with active work.") }
      for (mode, title) in [(ProductionReport.Mode.active, "No work areas reported"),
                            (.paused, "System paused"), (.degraded, "System degraded")] {
        let empty = ProductionReport.Snapshot(checked: 1000, mode: mode, lanes: [])
        guard empty.summary(previous: true).detail == nil,
          empty.alert(at: start) == (mode == .active ? nil : title),
          empty.summary(previous: false).heading == title,
          empty.summary(previous: true).heading == "Previous report · " + title
        else { throw ReviewError("Empty report claimed a worker state.") }
      }
      for (old, bad) in [("Art", "Mix"), ("active", "unknown"), ("active", "paused"),
                         ("active", "degraded"), ("waiting", "failed"),
                         ("Lighting", " "), ("1000", "-1"), ("count\":3", "count\":0"),
                         ("count\":2", "count\":1000001"), ("Sketches", String(repeating: "A", count: 161))] {
        guard (try? decode(fixture.replacingOccurrences(of: old, with: bad))) == nil
        else { throw ReviewError("Invalid production report accepted.") }
      }
    }

    private func checkBudget(_ owner: DeskManifest, device: String) throws {
      guard let episode = DeskEpisode.collect(owner, notes).first, let row = episode.redoSource,
            let panel = owner.administration else { throw ReviewError("Missing budget fixture.") }
      let scope = "series/" + row.episode
      let token = String(repeating: "b", count: 64)
      let data = Data("""
        {"\(scope)":{"item":"\(row.id)","revision":\(row.revision),
        "drawingCap":{"token":"\(token)","used":3,"limit":5,"inherited":true,"uncertain":1}}}
        """.utf8)
      var sample = owner
      sample.administration = DeskAdministration(episodeBudgets: try JSONDecoder().decode(EpisodeBudgets.self, from: data),
        token: panel.token, admins: [device], scopes: [.init(id: "series", title: row.show),
          .init(id: scope, title: row.episode)], members: panel.members, limits: [:], history: [])
      defer { doc = owner }
      doc = sample
      guard let offer = budgetOffer(episode.scope, category: .drawingCap),
            budgetOffer(episode.scope, category: .recordingCap) == nil,
            try limitRequest(offer, value: "6") == ["adminV1":panel.token,"target":device,
              "scope":scope,"role":"drawingCap","value":"6","budget":token],
            ["5","-1","6.5","07","100001"].allSatisfy({ (try? limitRequest(offer, value: $0)) == nil })
      else { throw ReviewError("Unsafe episode limit.") }
      doc = owner
      guard (try? limitRequest(offer, value: "7")) == nil else { throw ReviewError("Used a stale balance.") }
    }

    private func checkEpisodeFlow(_ owner: DeskManifest, device: String) throws {
      guard let episode = DeskEpisode.collect(owner, notes).first, let row = episode.redoSource else {
        throw ReviewError("Missing episode scope.")
      }
      let dialogue = EpisodeFlow.RedoDraft.dialogue(["Missing", "Reader · Intro", "Pilot · Yes", "Guide · Yes", "Guide · "])
      guard dialogue.map(\.words) == ["Intro"] else { throw ReviewError("Ambiguous line offered for replacement.") }
      let changes = EpisodeFlow.RedoDraft(kind: .cast, library: owner.id, device: device,
        edition: episode.edition, source: row, names: [])
      let request = try redoFeedback(changes, targets: ["Pilot", "Guide"], note: "More energy")
      let wrong = EpisodeFlow.RedoDraft(kind: .cast, library: owner.id, device: device,
        edition: "old", source: row, names: [])
      let other = EpisodeFlow.RedoDraft(kind: .script, library: owner.id, device: "other",
        edition: episode.edition, source: row, names: [])
      guard request.anchor["episodeRedo"] == "cast", request.anchor["edition"] == episode.edition,
        Set(request.anchor.keys) == ["episodeRedo","targets","direction","edition"],
        (try? redoFeedback(wrong, targets: ["Guide"], note: "")) == nil,
        (try? redoFeedback(other, targets: [], note: "New ending")) == nil,
        (try? EpisodeRedo.cast.request(targets: [], note: "")) == nil,
        (try? EpisodeRedo.cast.request(targets: ["Pilot","Pilot"], note: "")) == nil,
        (try? EpisodeRedo.scene.request(targets: ["1","2"], note: "")) == nil,
        (try? EpisodeRedo.script.request(targets: [], note: " ")) == nil,
        (try? EpisodeRedo.script.request(targets: ["A"], note: "A")) == nil,
        try EpisodeRedo.script.request(targets: ["A"], note: "B").text == "Adjust script\nA\nB",
        try EpisodeRedo.scene.request(targets: ["Opening"], note: "").anchor["episodeRedo"] == "scene",
        try EpisodeRedo.script.request(targets: [], note: "Shorten the ending").anchor["episodeRedo"] == "script"
      else { throw ReviewError("Episode request scope or action mismatch.") }
      let event = DeskEvent(version: 1, library: owner.id, id: UUID().uuidString, author: Self.author,
        item: row.id, action: "reopen", text: request.text, revision: row.revision, parent: nil,
        created: Date.now.timeIntervalSince1970, anchor: request.anchor, attachments: [])
      notes.insert(try DeskStore.event(JSONEncoder().encode(event), owner), at: 0)
      defer { notes.removeAll { $0.id == event.id } }
      guard (try? redoFeedback(changes, targets: ["Guide", "Pilot"], note: "More energy")) == nil
      else { throw ReviewError("Repeated an unsent episode change.") }
      let evidence = try JSONEncoder().encode([row.id:["revision":String(row.revision),
        "script":"complete","casting":"selected","audio":"complete","review":"waiting","scenes":"blocked"]])
      var sample = owner
      sample.episodePhasesV1 = try JSONDecoder().decode(EpisodePhaseReport.self, from: evidence)
      sample.pictureDispatch = [row.id: PictureDispatch(key: "sample", state: .complete, shots: 4)]
      let snapshot = EpisodePhase.snapshot(episode, doc: sample, desk: self,
                                          due: Set(episode.current.map(\.id)), at: .now)
      guard snapshot[.board]?.label == "Complete", snapshot[.script]?.label == "Waiting for human review",
        snapshot[.casting]?.label == "Voices selected", snapshot[.audio]?.label == "Complete",
        snapshot[.review]?.label == "Waiting on prerequisites", snapshot[.scenes]?.label == "Blocked",
        EpisodePhase.Status().label == "Not reported",
        EpisodePhase.Status(lanes: [.queued,.running]).label == "Queued · Working"
      else { throw ReviewError("Episode phase display changed.") }
    }

    private func checkSystemRecovery(_ original: DeskManifest, device: String) async throws {
      let fixture = DeskDrive.network
      let client = Bundle.main.object(forInfoDictionaryKey: "ReviewDriveClient") as? String ?? ""
      guard let link = autoLink, let item = original.items.first else { throw ReviewError("Missing owner setup.") }
      let binding = DriveLibrary(drive: DeskDrive(client: client, folder: "selected", refresh: "test"),
        writable: true, replyID: "slot", replyName: "phone-feedback.json", replySlot: link.slot)
      let cached = file("production.json")
      let initial = try DeskStore.bytes(cached)
      let oldNotes = notes
      let note = DeskEvent(version: 1, library: original.id, id: UUID().uuidString, author: Self.author,
        item: item.id, action: "note", text: "Check timing.", revision: item.revision, parent: nil,
        created: Date.now.timeIntervalSince1970, anchor: [:], attachments: [])
      let pendingFile = file("event-" + note.id + ".json")
      try DeskStore.immutable(JSONEncoder().encode(note), pendingFile)
      let writes = await fixture.updates
      try binding.save(original.id)
      defer {
        clearProductionSystem()
        DriveLibrary.forget(original.id)
        try? initial.write(to: cached, options: .atomic)
        try? FileManager.default.removeItem(at: pendingFile)
        notes = oldNotes
        doc = original
      }
      var owner = original
      owner.administration = DeskAdministration(token: String(repeating: "a", count: 64), admins: [device],
        scopes: [], members: [.init(id: device, user: "Tester", label: "Device", enabled: true,
          owner: true, rules: [:], research: [])], limits: [:], history: [])
      let source = URL.documentsDirectory.appendingPathComponent("synthetic-owner.json")
      defer { try? FileManager.default.removeItem(at: source) }
      let saved = try JSONEncoder().encode(owner)
      try saved.write(to: source)
      try await readIndex(source, expected: original.id, native: binding)
      try checkEpisodeFlow(owner, device: device)
      try checkBudget(owner, device: device)
      let events = notes.map(\.id)
      guard outgoing.contains(pendingFile), events.contains(note.id) else { throw ReviewError("Missing pending note.") }
      let now = Int(Date.now.timeIntervalSince1970)
      let report = Data("""
        {"library":"\(original.id)","productionSystemV1":{"checked":\(now),"mode":"degraded","lanes":[]}}
        """.utf8)
      owner.workerSeen = now
      let fresh = try JSONEncoder().encode(owner)
      await fixture.set(["production.json":saved, SystemFile.name:report])
      await refreshProductionSystem()
      guard productionSystem != nil, systemIssue == nil else { throw ReviewError("Owner report unavailable.") }
      await fixture.set(["production.json":saved])
      await refreshProductionSystem()
      guard productionSystem == nil, productionSystemData == nil, systemIssue != nil else {
        throw ReviewError("A withdrawn report stayed visible.")
      }
      await fixture.set(["production.json":saved, SystemFile.name:report])
      await refreshProductionSystem()
      guard productionSystem != nil, systemIssue == nil else { throw ReviewError("Owner report retry failed.") }
      try fresh.write(to: cached, options: .atomic)
      await fixture.set(["production.json":fresh, SystemFile.name:report])
      await refreshProductionSystem()
      guard systemIssue?.needsLibrary == true, productionSystem == nil, productionSystemData == nil
      else { throw ReviewError("A changed index left a protected report visible.") }
      try saved.write(to: cached, options: .atomic)
      await fixture.set(["production.json":Data("broken".utf8), SystemFile.name:report])
      await syncProductionLibrary()
      guard systemIssue?.needsLibrary == true, productionSystem == nil, try DeskStore.bytes(cached) == saved
      else { throw ReviewError("Invalid library replaced the previous index or removed recovery.") }
      let older = Data(String(decoding: report, as: UTF8.self).replacingOccurrences(of: String(now), with: String(now - 30)).utf8)
      await fixture.set(["production.json":fresh, SystemFile.name:older])
      await syncProductionLibrary()
      guard productionSystem == nil, systemIssue != nil else { throw ReviewError("Index change rolled back the report.") }
      await fixture.set(["production.json":fresh, SystemFile.name:report])
      await refreshProductionSystem()
      guard try DeskStore.bytes(cached) == fresh, productionSystem?.productionSystemV1.mode == .degraded,
            systemIssue == nil, notes.map(\.id) == events, outgoing.contains(pendingFile), await fixture.updates == writes
      else { throw ReviewError("Inline refresh lost feedback, wrote to Drive or failed to recover.") }
      await fixture.set(["production.json":initial, SystemFile.name:report])
      await refreshProductionSystem()
      await syncProductionLibrary()
      guard !canSeeProductionSystem, productionSystem == nil, productionSystemData == nil,
            notes.map(\.id) == events, await fixture.updates == writes
      else { throw ReviewError("Lost owner access still displayed production.") }
      await fixture.set([:])
    }

    func checkDesk(_ step: String) async {
      let docs = URL.documentsDirectory
      let source = docs.appendingPathComponent("Exchange")
      do {
        if step == "decisions" || step == "decisionReceipt" {
          for _ in 0..<80 where busy { try await Task.sleep(for: .milliseconds(90)) }
          let index = docs.appendingPathComponent("decisions.json")
          if step == "decisions" { await sync(index: index) }
          guard let d = doc, d.id == "decisions", indexOnly,
            let row = d.items.first(where: { $0.id == "draft" }),
            let reference = d.items.first(where: { $0.id == "reference" }),
            decisionStatus(reference) == "No decision requested"
          else { throw ReviewError(error ?? "Missing reference or decision.") }
          let grouped = DeskEpisode.collect(d, notes)
          guard grouped.count == 1, Set(grouped[0].current.map(\.id)) == [row.id, reference.id],
            grouped[0].history.isEmpty, grouped[0].route().hasPrefix("episode:"),
            !DeskStore.valid(grouped[0].route()), grouped[0].events.count == notes.filter({ $0.library == d.id }).count
          else { throw ReviewError("Episode grouping lost work, assets or notes.") }
          let split = grouped[0].contents(requests: d.requests, assigned: [row.id], author: Self.author) { _ in false }
          let noMatch = grouped[0].contents(requests: d.requests, assigned: [row.id], author: Self.author,
                                            excluding: [row.id]) { _ in false }
          guard split.reviews == [row], split.assets == [reference], split.submissions.isEmpty,
                split.production.isEmpty, noMatch.reviews.isEmpty, noMatch.assets == [reference],
                !hasPending([]) else { throw ReviewError("Episode sections duplicated or hid current work.") }
          // The two steps run in separate launches. Counts, titles and filters are not identities.
          let saved = DeskSection(d.id, "work.saved", "Saved decisions · \(notes.count)") { EmptyView() }
          let group = DeskSection(d.id, "browse.path." + row.path, row.path) { EmptyView() }
          let stage = DeskSection(d.id, "work.stage." + row.path, row.path, nested: true) { EmptyView() }
          let feedback = DeskSection(d.id, "notes.path." + row.path, row.path) { EmptyView() }
          let due = DeskSection(d.id, "work.due", "Needs your review") { EmptyView() }
          let other = DeskSection("other", "work.saved", "Saved decisions") { EmptyView() }
          let firstRun = step == "decisions"
          try checkOrder(d.id, firstRun: firstRun)
          guard saved.expanded == firstRun, group.expanded == firstRun,
            stage.expanded != firstRun, feedback.expanded == firstRun,
            due.expanded, other.expanded
          else { throw ReviewError("Section preferences were lost or leaked across groups.") }
          for section in [saved, group, stage, feedback] { section.expanded.toggle() }

          if firstRun {
            try await checkOpeningRecovery()
            guard backgroundEnabled, autoLink == nil else { throw ReviewError("Connected refresh default missing.") }
            setBackground(false)
            defaultBackgroundIfConnected()
            guard !backgroundEnabled, await refreshInBackground() == false else {
              throw ReviewError("Explicit background opt-out overwritten.")
            }
            setBackground(true)
            guard backgroundEnabled, !DeskRefresh.enabled("other"), autoLink == nil,
              await refreshInBackground(), autoLink == nil else { throw ReviewError("Background access changed sending.") }
          }

          let approval = try DeskItem.DecisionMode.draft.submission(
            "pass", reviewed: true, comment: "", anchor: [:])
          if step == "decisions" {
            await open(row)
            finishDecision(row)
            guard path.last == row.id, decisionStatus(row) == nil else {
              throw ReviewError("Exited without a saved decision.")
            }
            try add(row, action: "decision", text: approval.text, anchor: approval.anchor)
            finishDecision(row)
            guard path.isEmpty, decisionStatus(row) == "Decision saved · Export feedback",
              outgoing.count == 1
            else { throw ReviewError("Missing local confirmation or return to list.") }
          } else {
            await sync(index: index)
            guard decisionStatus(row) == "Decision received", outgoing.isEmpty else {
              throw ReviewError(error ?? "Missing exact receipt after reopening.")
            }
          }
          if step == "decisionReceipt", let event = notes.first(where: { $0.action == "decision" }) {
            let receiptURL = file("receipt-\(event.id).json")
            let validReceipt = try Data(contentsOf: receiptURL)
            let hash = DeskStore.hash(try Data(contentsOf: file("event-\(event.id).json")))
            let previousDoc = doc
            var applied = DeskManifest(work: d.work, acknowledgments: [event.id:hash],
              version: 1, id: d.id, title: d.title, items: d.items)
            applied.applications = [event.id: ApplicationResult(state: .applied, sha256: hash)]
            let bytes = try JSONEncoder().encode(applied)
            var invalid = try JSONSerialization.jsonObject(with: bytes) as! [String: Any]
            invalid["applications"] = [event.id: ["sha256": hash, "state": "applied", "note": "unexpected"]]
            guard (try? DeskStore.manifest(JSONSerialization.data(withJSONObject: invalid))) == nil else {
              throw ReviewError("Unexpected application fields.")
            }
            invalid["applications"] = NSNull()
            guard (try? DeskStore.manifest(JSONSerialization.data(withJSONObject: invalid))) == nil else {
              throw ReviewError("Explicit null application map.")
            }
            doc = applied
            guard transferStatus(event).hasPrefix("Applied") else { throw ReviewError("Missing application.") }
            let eventFile = file("event-\(event.id).json")
            let originalBytes = try Data(contentsOf: eventFile)
            try (originalBytes + Data([32])).write(to: eventFile, options: .atomic)
            let substituted = transferStatus(event)
            try originalBytes.write(to: eventFile, options: .atomic)
            try FileManager.default.removeItem(at: receiptURL)
            let missingReceipt = transferStatus(event)
            try validReceipt.write(to: receiptURL, options: .atomic)
            guard !substituted.hasPrefix("Applied"), !missingReceipt.hasPrefix("Applied") else {
              throw ReviewError("Missing receipt or substituted event accepted.")
            }
            applied.applications = [event.id: ApplicationResult(state: .applied, sha256: String(repeating: "0", count: 64))]
            guard (try? DeskStore.manifest(JSONEncoder().encode(applied))) == nil else {
              throw ReviewError("Unbound application.")
            }
            let outcomes: [(ApplicationResult.State, String)] = [
              (.pending, "processing pending"), (.held, "a hold"), (.rejected, "rejection"), (.superseded, "earlier revision")]
            for (state, label) in outcomes {
              applied.applications = [event.id: ApplicationResult(state: state, sha256: hash)]
              doc = try DeskStore.manifest(JSONEncoder().encode(applied))
              let retry = state == .rejected && doc?.requests[row.id]?.state == .action && !decisionRestricted(row)
              guard transferStatus(event).contains(label),
                    decisionStatus(row) == (retry ? nil : transferStatus(event)),
                    !retry || doc?.assigned(notes,author: Self.author,rejected: rejectedDecision).contains(row) == true
              else { throw ReviewError("Wrong application result or lost decision recovery.") }
            }
            applied.applications = nil
            doc = try DeskStore.manifest(JSONEncoder().encode(applied))
            guard transferStatus(event).hasPrefix("Received") else { throw ReviewError("Stale application.") }
            doc = previousDoc
            let wrong = DeskStore.Receipt(event: event.id, sha256: String(repeating: "0", count: 64))
            try JSONEncoder().encode(wrong).write(to: receiptURL, options: .atomic)
            defer { try? validReceipt.write(to: receiptURL, options: .atomic) }
            guard decisionStatus(row) != "Decision received", pending == 1, outgoing.count == 1,
              (try? DeskStore.acceptReceipt(JSONEncoder().encode(wrong), id: event.id, in: root)) == nil
            else { throw ReviewError("Mismatched receipt treated as delivered.") }
            try DeskStore.acceptReceipt(validReceipt, id: event.id, in: root)
            guard decisionStatus(row) == "Decision received", pending == 0, outgoing.isEmpty,
              try DeskStore.events(root, d).count == 1
            else { throw ReviewError("Exact receipt did not recover the original decision.") }
          }
          let output = docs.appendingPathComponent("tablet-feedback.json")
          if step == "decisions" {
            await connectFeedback(output)
            guard autoLink != nil, sendIssue == nil, outgoing.count == 1, pollSeconds == 45,
              decisionStatus(row) == "Decision saved · Awaiting receipt"
            else { throw ReviewError(error ?? "Auto-Send was not enabled.") }
            let prior = try Data(contentsOf: output)
            try await sendFeedback()
            guard try Data(contentsOf: output) == prior else { throw ReviewError("Duplicate upload.") }
          } else {
            guard let link = autoLink, sendIssue == nil else { throw ReviewError("Lost the feedback link.") }
            guard backgroundEnabled, await refreshInBackground() else { throw ReviewError("Background refresh lost on relaunch.") }
            setBackground(false)
            guard !backgroundEnabled, await refreshInBackground() == false, autoLink?.identifier == link.identifier,
              pollSeconds == 45, status == "Feedback file checked", pending == 0
            else { throw ReviewError("Pairing retry skipped.") }
            var paired = d
            paired.processingDevices = [link.identifier]
            try JSONEncoder().encode(paired).write(to: index)
            await sync(quiet: true)
            await sync(quiet: true)
            guard pollSeconds == 90, status == "Up to date · Auto-Send"
            else { throw ReviewError("Paired feedback did not become idle.") }
            try checkProductionSystem(link.identifier)
            try await checkSystemTransport()
            try await checkSystemRecovery(paired, device: link.identifier)
            let beforeDisable = doc
            doc?.administration = DeskAdministration(token: "fixture", admins: [], scopes: [],
              members: [.init(id: link.identifier, user: "Tester", label: "Device", enabled: false,
                              owner: false, rules: [:], research: [])], limits: [:], history: [])
            setBackground(true)
            guard deviceDisabled, !self.paired, !canPair, await refreshInBackground() == false else { throw ReviewError("Disabled device retained access.") }
            setBackground(false)
            doc = beforeDisable
            func changeState(_ state: DeskRequest.State) async throws -> DeskManifest {
              let updated = DeskManifest(work: paired.work?.map {
                $0.item == reference.id ? DeskRequest(item: reference.id, label: "Source", state: state) : $0
              }, acknowledgments: paired.acknowledgments, processingDevices: paired.processingDevices,
                version: paired.version, id: paired.id, title: paired.title, items: paired.items)
              try JSONEncoder().encode(updated).write(to: index)
              await sync(quiet: true)
              return updated
            }
            _ = try await changeState(.action)
            await open(reference)
            guard decisionStatus(reference) == nil else { throw ReviewError("Expected active item.") }
            var held = try await changeState(.waiting)
            let priority = String(repeating: "b", count: 64)
            let running = DeskActivity(state: .running, since: 900, checked: 1000)
            held.activity = [reference.id: running]
            let live = try DeskStore.manifest(JSONEncoder().encode(held))
            let sampleTime = Date(timeIntervalSince1970: 1000)
            guard live.activity?[reference.id]?.display(at: sampleTime) == .running,
              running.display(at: sampleTime.addingTimeInterval(300)) == .running,
              DeskActivity(state: .queued, since: 900, checked: 1000).display(at: sampleTime) == .queued,
              DeskActivity(state: .queued, since: 900, checked: 1000).display(at: sampleTime.addingTimeInterval(601)) == .queued,
              DeskActivity(state: .stalled, since: 900, checked: 1000).display(at: sampleTime.addingTimeInterval(601)) == .stalled
            else { throw ReviewError("Clock changed activity status.") }
            var unsafe = held
            unsafe.activity = [row.id: running]
            guard (try? DeskStore.manifest(JSONEncoder().encode(unsafe))) == nil
            else { throw ReviewError("Activity overlapped a decision.") }
            held.followUps = [reference.id: priority]
            held.pairingAdmins = [link.identifier]
            try JSONEncoder().encode(held).write(to: index)
            await sync(quiet: true)
            guard paired.processingDevices?.contains(link.identifier) == true, canPair,
              syncSummary == "Auto-Send · Paired",
              (try? prioritize(reference, key: "old")) == nil
            else { throw ReviewError("Stale follow-up or missing pairing.") }
            guard decisionStatus(reference) == "Waiting on production",
              (try? add(reference, action: "decision", text: "Pass", anchor: [:])) == nil,
              try DeskStore.events(root, d).count == 1
            else { throw ReviewError("Held item accepted an obsolete decision.") }
            func outgoingPairing() throws -> FeedbackLink.Pairing? {
              let data = try Data(contentsOf: output)
              guard let packet = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                let encoded = packet["body"] as? String, let bytes = Data(base64Encoded: encoded),
                let body = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] else {
                throw ReviewError("Missing signed feedback batch.")
              }
              guard let request = body["pairing"] else { return nil }
              return try JSONDecoder().decode(FeedbackLink.Pairing.self,
                from: JSONSerialization.data(withJSONObject: request))
            }
            let now = Date().timeIntervalSince1970
            for created in [now - 601, now + 1000] {
              guard !FeedbackLink.Pairing(id: "time", code: "id", created: created).pending(in: held)
              else { throw ReviewError("Pairing outside its time window.") }
            }
            let peer = String(repeating: "A", count: 20)
            let original = try Data(contentsOf: output)
            try Data("unavailable".utf8).write(to: output)
            await requestPairing(peer, library: d.id)
            guard let retryID = autoLink?.pairing?.id, sendIssue != nil else {
              throw ReviewError("Pairing identity lost on failed send.")
            }
            error = nil
            try original.write(to: output)
            await sync()
            guard autoLink?.pairing?.id == retryID, autoLink?.pairing?.code == peer, pending == 0 else {
              throw ReviewError("Pairing failed or created a review event.")
            }
            guard let request = autoLink?.pairing, pairingPending,
              pollSeconds == 45 else { throw ReviewError("Lost active pairing request.") }
            guard let sent = try outgoingPairing(), sent.id == request.id,
              sent.created == request.created, sent.code == peer
            else { throw ReviewError("Signed batch missing pairing fields.") }
            await sync()
            guard try outgoingPairing()?.id == sent.id else { throw ReviewError("Lost pairing on retry.") }
            held.pairingResults = [request.id: "expired"]
            guard request.pending(in: held) else { throw ReviewError("Unknown pairing result.") }
            held.pairingResults = [request.id: "paired"]
            var expired = request
            expired.result = "expired"
            guard expired.reconciled(in: held).result == "paired",
              !request.pending(in: held) else { throw ReviewError("Pairing still pending.") }
            let completed = expired.reconciled(in: held)
            var conflicting = held
            conflicting.pairingResults = [request.id: "declined"]
            guard completed.reconciled(in: conflicting).result == "conflict"
            else { throw ReviewError("Changed pairing result.") }
            status = "Waiting for save"
            try prioritize(reference, key: priority)
            guard (try? prioritize(reference, key: priority)) == nil,
              hasFollowUp(reference, key: priority),
              let help = productionRequest(reference, key: priority),
              help.anchor == ["priorityV1": priority],
              !help.matchesPriority(priority, library: "other", row: reference, author: Self.author),
              !help.matchesPriority(priority, library: doc?.id, row: reference, author: "other"),
              productionRequest(reference, key: String(repeating: "f", count: 64)) == nil
            else { throw ReviewError("Follow-up duplicated.") }
            func alteredHelp(_ revision: Int, _ anchor: [String:String]) -> DeskEvent {
              DeskEvent(version: help.version, library: help.library, id: help.id, author: help.author,
                item: help.item, action: help.action, text: help.text, revision: revision, parent: nil,
                created: help.created, anchor: anchor, attachments: [])
            }
            for invalid in [alteredHelp(help.revision + 1, help.anchor),
                            alteredHelp(help.revision, ["priorityV1": priority, "other": priority])] {
              guard !invalid.matchesPriority(priority, library: doc?.id, row: reference, author: Self.author)
                else { throw ReviewError("Mismatched priority request.") }
            }
            // Let the immediate save finish, then retry the same paired, unacknowledged event.
            for _ in 0..<100 {
              try await Task.sleep(for: .milliseconds(50))
              if !busy && status == "Feedback file checked" { break }
            }
            guard !busy, status == "Feedback file checked", sendIssue == nil, pending == 1
            else { throw ReviewError("Immediate Auto-Send never completed.") }
            let sentBytes = try Data(contentsOf: output)
            let pendingFiles = outgoing
            let wrapped = NSError(domain: "Synthetic", code: 2, userInfo: [
              NSUnderlyingErrorKey: NSError(domain: NSCocoaErrorDomain, code: 4097)])
            guard Self.interruptedProvider(wrapped),
              !Self.interruptedProvider(ReviewError("Conflicting version")),
              !Self.interruptedProvider(NSError(domain: NSCocoaErrorDomain, code: 4102))
            else { throw ReviewError("Retried a non-transport error.") }
            simulateReadInterruptions = 3
            await sync()
            guard simulateReadInterruptions == 1, indexIssue != nil, sendIssue == nil,
              error?.contains("production.json") == true, syncSummary.contains("1 unconfirmed"),
              outgoing == pendingFiles, try Data(contentsOf: output) == sentBytes
            else { throw ReviewError("Missing receipt mistaken for failed delivery.") }
            error = nil
            await sync(quiet: true)
            guard simulateReadInterruptions == 0, indexIssue == nil, sendIssue == nil,
              pending == 1, try Data(contentsOf: output) == sentBytes
            else { throw ReviewError("Library retry changed a saved submission.") }
            simulateSendInterruptions = 3
            await sync()
            guard simulateSendInterruptions == 1, indexIssue == nil, sendIssue != nil,
              error?.contains("Change feedback file") == true, outgoing == pendingFiles,
              try Data(contentsOf: output) == sentBytes
            else { throw ReviewError("A feedback failure was not recoverable.") }
            error = nil
            status = "Retry"
            await sync(quiet: true)
            guard simulateSendInterruptions == 0, try Data(contentsOf: output) == sentBytes
            else { throw ReviewError("A retry duplicated delivery.") }
            guard pending == 1, pollSeconds == 45, status == "Feedback file checked",
              sendIssue == nil, let note = notes.first(where: { $0.action == "note" })
            else { throw ReviewError("Paired retry skipped an outstanding note.") }
            let event = try Data(contentsOf: file("event-\(note.id).json"))
            let acknowledged = DeskManifest(work: held.work,
              acknowledgments: (paired.acknowledgments ?? [:]).merging([note.id: DeskStore.hash(event)]) { _, new in new },
              processingDevices: paired.processingDevices, pairingAdmins: held.pairingAdmins, pairingResults: held.pairingResults, version: paired.version,
              id: paired.id, title: paired.title, items: paired.items)
            try JSONEncoder().encode(acknowledged).write(to: index)
            await sync(quiet: true)
            await sync(quiet: true)
            guard pending == 0, pollSeconds == 90 else { throw ReviewError("Receipt did not restore idle polling.") }
            var cleared = acknowledged
            cleared.pairingResults = nil
            try JSONEncoder().encode(cleared).write(to: index)
            await sync()
            guard !pairingPending, autoLink?.pairing?.result == "paired", try outgoingPairing() == nil
            else { throw ReviewError("Terminal pairing was replayed.") }
            await requestPairing(peer, library: d.id)
            cleared.pairingAdmins = nil
            try JSONEncoder().encode(cleared).write(to: index)
            await sync()
            guard !canPair, autoLink?.pairing == nil, try outgoingPairing() == nil
            else { throw ReviewError("Revoked pairing was resent.") }
            let stopping = Task { @MainActor in self.stopSending() }
            try await sendFeedback()
            await stopping.value
            await sync()
            guard autoLink == nil else { throw ReviewError("A late write restored Auto-Send.") }
            await connectFeedback(output)
            guard autoLink != nil else { throw ReviewError("Explicit reconnect failed.") }
            notes = []
            await sync()
            guard notes.count == 2, pending == 0 else {
              throw ReviewError("Manual sync did not reconcile local events.")
            }
            guard try await readIndex(index, expected: d.id, stale: true, reuse: true) else {
              throw ReviewError("Stale bookmark was skipped.")
            }
            let check = String(repeating: "f", count: 64)
            var updated = cleared
            updated.activity = [reference.id: DeskActivity(state: .stalled, since: 900, checked: 1000)]
            updated.steps = [reference.id: DeskStep(kind: .research, key: check,
              claims: ["C001": [reference.blocks[0].id]], checked: nil, ok: nil)]
            updated.workerSeen = 999
            updated.reported = 1000
            try JSONEncoder().encode(updated).write(to: index)
            await sync()
            guard doc?.workerSeen == 999, doc?.steps?[reference.id]?.claims?["C001"] == [reference.blocks[0].id],
              (try? recheck(reference, key: priority)) == nil else { throw ReviewError("Bad step binding.") }
            for kind in [DeskStep.Kind.research, .recordings, .listen, .inspect] {
              let done = DeskStep(kind: kind, key: check, claims: nil, checked: 1000, ok: true)
              let failed = DeskStep(kind: kind, key: check, claims: nil, checked: 1000, ok: false)
              guard done.canRequestCheck == (kind == .inspect), failed.canRequestCheck,
                failed.handoff(paired: true) == .stalled,
                done.handoff(paired: true) == (kind == .research ? .research : kind == .listen ? .listener : kind == .recordings ? .production : .stalled),
                failed.heading == "Mac check failed", kind != .inspect || done.heading == "Diagnostics complete",
                kind != .research || done.heading == "Researcher sign-off required"
              else { throw ReviewError("A completed check must not offer another human sign-off check.") }
            }
            simulateReadInterruptions = 2
            try recheck(reference, key: check)
            guard requestedCheck(reference, key: check), (try? recheck(reference, key: check)) == nil,
              (try? recheck(row, key: check)) == nil else { throw ReviewError("Duplicate check.") }
            for _ in 0..<100 {
              try await Task.sleep(for: .milliseconds(50))
              if !busy && status == "Feedback file checked" { break }
            }
            guard pending == 1, !busy, sendIssue == nil, indexIssue != nil,
              let envelope = try JSONSerialization.jsonObject(with: Data(contentsOf: output)) as? [String: Any],
              let body = envelope["body"] as? String, let bytes = Data(base64Encoded: body),
              let batch = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              let sentEvents = batch["events"] as? [String], sentEvents.count == 1,
              let only = outgoing.first, try Data(contentsOf: only).base64EncodedString() == sentEvents[0],
              batch["pairing"] == nil
            else { throw ReviewError("Paired delivery failed during a library outage.") }
            await sync()
            guard indexIssue == nil, sendIssue == nil, pending == 1 else {
              throw ReviewError("A refresh incorrectly cleared a pending event.")
            }
            let member = DeskAdministration.Member(id: check, user: "Tester", label: "Phone", enabled: true,
              owner: false, rules: ["series":["audio":false], "series/E02":["audio":true,"generation":false]], research: [])
            let directory = DeskAdministration(token: check, admins: [], scopes: [.init(id:"series", title:"Example")],
              members:[member], limits:[:], history:[])
            guard directory.denies(member, role:"audio", show:"Example", episode:"E01"),
              !directory.denies(member, role:"audio", show:"Example", episode:"E02"),
              directory.denies(member, role:"generation", show:"Example", episode:"E02"),
              directory.denies(member, role:"research", show:"Example", episode:"E02")
            else { throw ReviewError("Incorrect role inheritance.") }
            let job = DeskAssignment(token: priority, state: .available, cues: [])
            var action = DeskStep(kind: .listen, key: check, claims: nil, checked: 1000, ok: true)
            action.assignment = job
            updated.steps = [reference.id: action]
            try JSONEncoder().encode(updated).write(to: index)
            await sync()
            guard doc?.steps?[reference.id]?.assignment?.token == priority,
              !action.canRequestCheck, !job.valid(for: .recordings),
              (try? createAssignment(reference, token: check)) == nil,
              (try? createAssignment(row, token: priority)) == nil else {
              throw ReviewError("Wrong assignment target.")
            }
            try createAssignment(reference, token: priority)
            guard productionPhase(reference, at: Date()) == .sent,
              requestedAssignment(reference, job), (try? createAssignment(reference, token: priority)) == nil
            else { throw ReviewError("Repeated listener assignment.") }
            let takes = DeskAssignment(token: check, state: .ready,
              cues: [.init(number: 1, state: .timing, overMS: 42)], code: String(check.prefix(12)).uppercased())
            guard takes.valid(for: .recordings), !takes.valid(for: .listen) else {
              throw ReviewError("Wrong recording list.")
            }
            guard (try? requestRemoteReview(reference, token: check)) == nil else {
              throw ReviewError("Stale remote request.")
            }
            try requestRemoteReview(reference, token: priority)
            guard remoteRequest(reference, job)?.anchor == ["remoteReviewV1": priority],
              (try? requestRemoteReview(reference, token: priority)) == nil else {
              throw ReviewError("Repeated remote request.")
            }
            guard let remote = remoteRequest(reference, job) else { throw ReviewError("Lost remote request.") }
            let eventHash = DeskStore.hash(try Data(contentsOf: file("event-\(remote.id).json")))
            let currentDoc = doc
            let remoteReceipt = file("receipt-\(remote.id).json")
            let oldReceipt = try? Data(contentsOf: remoteReceipt)
            var rejected = DeskManifest(work: updated.work, acknowledgments: [remote.id:eventHash],
              version: 1, id: d.id, title: d.title, items: d.items)
            rejected.applications = [remote.id: ApplicationResult(state: .rejected, sha256: eventHash)]
            doc = rejected
            try Data().write(to: remoteReceipt)
            guard remoteRequest(reference, job) != nil else { throw ReviewError("Unverified rejection.") }
            try JSONEncoder().encode(DeskStore.Receipt(event: remote.id, sha256: eventHash)).write(to: remoteReceipt)
            guard remoteRequest(reference, job) == nil else { throw ReviewError("Rejected request blocked retry.") }
            rejected.applications = [remote.id: ApplicationResult(state: .superseded, sha256: eventHash)]
            doc = rejected
            guard remoteRequest(reference, job) == nil else { throw ReviewError("Superseded request blocked retry.") }
            let mismatched = String(repeating: "0", count: 64)
            var forged = DeskManifest(work: updated.work, acknowledgments: [remote.id:mismatched],
              version: 1, id: d.id, title: d.title, items: d.items)
            forged.applications = [remote.id: ApplicationResult(state: .rejected, sha256: mismatched)]
            doc = forged
            try JSONEncoder().encode(DeskStore.Receipt(event: remote.id, sha256: mismatched)).write(to: remoteReceipt)
            guard remoteRequest(reference, job) != nil else { throw ReviewError("Accepted a substituted remote receipt.") }
            if let oldReceipt { try oldReceipt.write(to: remoteReceipt) }
            else { try FileManager.default.removeItem(at: remoteReceipt) }
            doc = currentDoc
            var comparison = DeskStep(kind: .recordings, key: check, claims: nil, checked: 1000, ok: true)
            comparison.assignment = takes
            updated.steps = [reference.id: comparison]
            try JSONEncoder().encode(updated).write(to: index)
            await sync()
            guard productionPhase(reference, at: Date()) == .review,
              comparison.handoff(paired: false) == .access else { throw ReviewError("Missing remote option.") }
            try requestRemoteReview(reference, token: check)
            guard productionPhase(reference, at: Date()) == .sent,
              remoteRequest(reference, takes)?.anchor == ["remoteReviewV1": check]
            else { throw ReviewError("Request lost.") }
            comparison.assignment?.remoteStatus = .clearance
            guard comparison.assignment?.valid(for: .recordings) == false else {
              throw ReviewError("Unrequested delivery status.")
            }
            comparison.assignment?.remoteRequested = true
            var unchecked = DeskAssignment(token: check, state: .ready, cues: [.init(number: 2, state: .unchecked)])
            unchecked.remoteRequested = true
            unchecked.remoteStatus = .clearance
            guard unchecked.remoteHint?.contains("archive") == true, comparison.heading == "With production"
              else { throw ReviewError("Missing production handoff.") }
            var noTakes = DeskAssignment(token: check, state: .ready, cues: [.init(number: 2, state: .source)])
            noTakes.remoteRequested = true
            noTakes.remoteStatus = .clearance
            var partialArchive = DeskAssignment(token: check, state: .ready, cues: unchecked.cues + [.init(number: 3, state: .source)])
            partialArchive.remoteRequested = true
            partialArchive.remoteStatus = .clearance
            var partialTakes = DeskAssignment(token: check, state: .ready, cues: noTakes.cues + [.init(number: 3, state: .fits)])
            partialTakes.remoteRequested = true
            partialTakes.remoteStatus = .clearance
            guard partialTakes.remoteHint?.contains("missing recordings") == true
              else { throw ReviewError("Missing recording hidden by ready take.") }
            var transfer = comparison
            transfer.assignment?.remoteStatus = .transfer
            guard noTakes.remoteHint?.contains("no order") == true, partialArchive.remoteHint?.contains("missing recordings") == true,
              transfer.heading == "Sending review audio", transfer.assignment?.remoteHint == DeskAssignment.RemoteStatus.transfer.message
              else { throw ReviewError("Incorrect remote request guidance.") }
            unchecked.remoteStatus = .repair
            guard unchecked.remoteHint == DeskAssignment.RemoteStatus.repair.message else {
              throw ReviewError("Repair instructions obscured by archive status.")
            }
            updated.steps = [reference.id: comparison]
            try JSONEncoder().encode(updated).write(to: index)
            await sync()
            guard productionPhase(reference, at: Date()) == .production,
              (try? requestRemoteReview(reference, token: check)) == nil else {
              throw ReviewError("Missing production acknowledgment.")
            }
            let scheme = "https" + "://"
            let record = "archive.example.org/volume.pdf#page=6"
            guard DeskItem.Block(id: "link1", text: scheme + record).publicSource?.fragment == "page=6",
              DeskItem.Block(id: "claim", text: scheme + record).publicSource == nil,
              ["file:/tmp/index", scheme + "reader@" + record, scheme + "127.0.0.1/x",
               scheme + String(record.split(separator: "#")[0]) + "?auth=private"].allSatisfy({
                 DeskItem.Block(id: "link1", text: String($0)).publicSource == nil
               }) else { throw ReviewError("Unsafe source link.") }
            let audioFixture = Data("synthetic audio".utf8)
            let media = root.appendingPathComponent("sample.wav")
            try audioFixture.write(to: media)
            let listening = AudioDeskOffer(token: check, sha256: DeskStore.hash(audioFixture),
              lines: [], questions: ["clue": "Was anything missing?"], frames: 240, fps: 24)
            var enabled = DeskAssignment(token: priority, state: .ready, cues: [],
              code: String(priority.prefix(12)).uppercased())
            enabled.mobile = listening
            enabled.episodeReview = "episode-v1"
            var ambiguous = enabled
            ambiguous.remoteRequested = true
            guard !ambiguous.valid(for: .listen) else { throw ReviewError("Conflicting remote status.") }
            action.assignment = enabled
            updated.steps = [reference.id: action]
            try JSONEncoder().encode(updated).write(to: index)
            await sync()
            var approval = DeskAssignment(token: check, state: .ready, cues: [],
              code: String(check.prefix(12)).uppercased())
            approval.remoteRequested = true
            approval.deliveryKey = priority
            approval.remoteStatus = .clearance
            var grantStep = action
            grantStep.assignment = approval
            guard grantStep.handoff(paired: true) == .review, grantStep.handoff(paired: false) == .access,
                  grantStep.handoff(paired: true, submitted: true) == .sent, grantStep.heading == "Approve private copy",
                  approval.valid(for: .listen), !approval.valid(for: .recordings),
              (try? approveListeningCopy(reference, key: priority)) == nil
            else { throw ReviewError("Unissued first listen could be released.") }
            let clip = file(listening.sha256 + ".wav")
            let adjacent = index.deletingLastPathComponent().appendingPathComponent(listening.filename)
            try audioFixture.write(to: adjacent)
            try ReviewAudioFiles.open(listening, library: d.id, root: root)
            try FileManager.default.removeItem(at: adjacent)
            try ReviewAudioFiles.open(listening, library: d.id, root: root)
            try FileManager.default.removeItem(at: clip)
            // A provider's import may use an opaque name and disappear after the picker closes.
            let bundle = docs.appendingPathComponent(UUID().uuidString + ".zip")
            let second = Data("second synthetic recording".utf8)
            let extra = AudioDeskOffer(token: priority, sha256: DeskStore.hash(second),
              lines: [], questions: [:], frames: 48, fps: 24)
            let another = root.appendingPathComponent("another.wav")
            try second.write(to: another)
            var other = action
            other.assignment?.mobile = extra
            guard action.handoff(paired: true) == .listener, action.handoff(paired: false) == .access,
              action.handoff(paired: true, submitted: true) == .sent
            else { throw ReviewError("A ready listener task was misrouted.") }
            var returned = action
            returned.assignment?.mobile?.outcome = "blocked"
            guard returned.handoff(paired: true) == .stalled else { throw ReviewError("Missing return failure.") }
            returned.assignment?.mobile?.outcome = "recorded"
            guard returned.handoff(paired: true) == .production else { throw ReviewError("Repeated listener request.") }
            let stalled = DeskActivity(state: .stalled, since: 900, checked: 1000)
            let multiple = DeskManifest(work: [reference, row].map {
                DeskRequest(item: $0.id, label: "Listen", state: .waiting)
              }, acknowledgments: updated.acknowledgments, processingDevices: updated.processingDevices,
              activity: [row.id: stalled, reference.id: stalled],
              steps: [reference.id: action, row.id: other], version: d.version, id: d.id, title: d.title, items: d.items)
            try JSONEncoder().encode(multiple).write(to: index)
            await sync()
            let sleeve = try Archive(url: bundle, accessMode: .create)
            try sleeve.addEntry(with: listening.filename, fileURL: media)
            try sleeve.addEntry(with: extra.filename, fileURL: another)
            try sleeve.addEntry(with: "unexpected.wav", fileURL: another)
            try ReviewAudioFiles.open(listening, library: d.id, root: root, selected: bundle, mode: .libraryAudio)
            let shared = docs.appendingPathComponent("Review Audio (2).zip")
            try FileManager.default.moveItem(at: bundle, to: shared)
            guard ReviewAudioFiles.isLibraryImport(shared), !ReviewAudioFiles.isLibraryImport(bundle),
              let nonFile = URL(string: "sample:/Review%20Audio.zip"), !ReviewAudioFiles.isLibraryImport(nonFile)
            else { throw ReviewError("Wrong audio handoff route.") }
            try ReviewAudioFiles.open(extra, library: d.id, root: root)
            try FileManager.default.removeItem(at: clip)
            try FileManager.default.removeItem(at: file(extra.sha256 + ".wav"))
            await importReviewAudio(shared)
            guard audioImportMessage?.contains("2 assignments") == true, !importingAudio,
              self.paired else { throw ReviewError(audioImportMessage ?? "Shared audio unavailable.") }
            try FileManager.default.removeItem(at: shared)
            try ReviewAudioFiles.open(extra, library: d.id, root: root)
            try ReviewAudioFiles.open(listening, library: d.id, root: root)
            guard !FileManager.default.fileExists(atPath: file("unexpected.wav").path),
              UserDefaults.standard.data(forKey: "audio." + d.id) == nil
            else { throw ReviewError("An unassigned file or temporary bookmark was retained.") }
            try FileManager.default.removeItem(at: clip)
            try JSONEncoder().encode(updated).write(to: index)
            await sync()
            let library = docs.appendingPathComponent("AudioOnly", isDirectory: true)
            try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
            try JSONEncoder().encode(updated).write(to: library.appendingPathComponent("production.json"))
            let take = library.appendingPathComponent(listening.filename)
            try audioFixture.write(to: take)
            let outstanding = outgoing
            let slot = autoLink?.identifier
            await Task.yield()
            for _ in 0..<200 where busy { try await Task.sleep(for: .milliseconds(100)) }
            guard !busy else { throw ReviewError("Earlier feedback sync did not finish.") }
            await sync(libraryFolder: library)
            guard ReviewLibraryFolder.saved(d.id) != nil, self.paired, indexOnly,
              slot == autoLink?.identifier, outgoing == outstanding else {
              throw ReviewError(error ?? "Folder changed the feedback connection.")
            }
            await sync(libraryFolder: source)
            guard error != nil, self.paired, slot == autoLink?.identifier, outgoing == outstanding
            else { throw ReviewError("A different folder replaced the active library.") }
            error = nil
            await sync()
            guard indexIssue == nil else { throw ReviewError("Unable to refresh the saved folder.") }
            try ReviewAudioFiles.open(listening, library: d.id, root: root)
            try FileManager.default.removeItem(at: clip)
            try ReviewAudioFiles.open(listening, library: d.id, root: root)
            try FileManager.default.removeItem(at: clip)
            try Data("changed".utf8).write(to: take)
            guard (try? ReviewAudioFiles.open(listening, library: d.id, root: root)) == nil,
              self.paired, indexOnly else { throw ReviewError("Audio integrity or pairing failure.") }
            await sync(index: index)
            guard ReviewLibraryFolder.saved(d.id) == nil, self.paired, slot == autoLink?.identifier,
              outgoing == outstanding else { throw ReviewError("File recovery broke pairing.") }
            try ReviewAudioFiles.open(listening, library: d.id, root: root, selected: media, mode: .individual)
            try ReviewAudioFiles.check(file(listening.sha256 + ".wav"), sha: listening.sha256)
            guard enabled.valid(for: .listen), !listening.valid(takes),
              (try? ReviewAudioFiles.check(media, sha: priority)) == nil,
              (try? returnAudio(row, offer: listening, fields: [:])) == nil
            else { throw ReviewError("Incorrect audio scope.") }
            try checkSoundNotes(reference)
            try checkListenSave(reference, listening, extra)
            guard audioSubmitted(reference, token: check),
              (try? returnAudio(reference, offer: listening, fields: [:])) == nil else {
              throw ReviewError("Repeated listening response.")
            }
            try checkHeldListen(reference, listening)
            try await checkTimelineReturn()
            try checkSequence()
            let checklist = RightsChecklist(token: check, state: "blocked", last: "none", count: 0,
              sources: [.init(id: "S001", kind: "voice", reason: "study", shots: [])])
            let card = RightsChecklist.Detail(title: "Station", origin: "Example museum", preview: "Waiting room",
              basis: "Catalog entry", need: "Check the print", credit: "Museum", lane: "decision")
            let report = RightsChecklist(token: check, state: "blocked", last: "none", count: 0,
              sources: [.init(id: "S002", kind: "visual", reason: "study", shots: [1], detail: card),
                .init(id: "S003", kind: "visual", reason: "study", shots: [2], detail: card),
                .init(id: "S004", kind: "voice", reason: "study", shots: [3], detail: card)])
            var recorded = card
            recorded.outcome = "Draft prepared"
            recorded.territory = "Local"
            recorded.fileCheck = "matched"
            let rightsHeld = RightsChecklist(token: check, state: "blocked", last: "multiple", count: 1,
              sources: [.init(id: "S002", kind: "visual", reason: "study", shots: [1], detail: recorded)])
            let terms = RightsChecklist.Terms(scope: "screening", territory: "Local", evidence: "Signed record",
              conditions: "Credit on screen", expires: "2099-01-01")
            let termsText = String(decoding: try JSONEncoder().encode(terms), as: UTF8.self)
            let pair = RightsChecklist(token: check, state: "blocked", last: "none", count: 2,
              sources: [.init(id:"S001",kind:"sound",reason:"study",shots:[],detail:recorded),
                        .init(id:"S002",kind:"visual",reason:"study",shots:[1],detail:recorded)])
            guard pair.sharedTerritory(["S001","S002"]) == "Local",
              pair.sharedTerritory(["S001","S003"]) == nil,
              pair.allowsBatch(pair.sources.map { .init(target:$0.id, operation:"screen", note:termsText) }),
              !pair.allowsBatch([.init(target:"all",operation:"screen",note:termsText)]) else {
              throw ReviewError("Group approval lost source scope.")
            }
            let limit = Date().addingTimeInterval(86400)
            recorded.outcome = nil
            let eligible = RightsChecklist(token: check, state: "blocked", last: "none", count: 2,
              sources: pair.sources.map { var row = $0; row.detail = recorded; return row })
            let evidenceOnly = RightsChecklist.Detail(title: "Sample", origin: "Collection", preview: "Image",
              basis: "Source", need: "Verify", credit: "Museum", lane: "evidence", territory: "Local", fileCheck: "matched")
            let evidenceReport = RightsChecklist(token: check, state: "blocked", last: "none", count: 1,
              sources: [.init(id: "S002", kind: "visual", reason: "study", shots: [1], detail: evidenceOnly)])
            guard evidenceReport.valid, evidenceReport.openChoices.isEmpty,
              (try? evidenceReport.privateOverride(["S002"], through: limit)) == nil
            else { throw ReviewError("Approved a source still awaiting evidence.") }
            let overrides = try eligible.privateOverride(["S001","S002"], through: limit)
            var expiredSource = recorded
            expiredSource.sourceEnd = "2001-01-01"
            let expiredSourceReport = RightsChecklist(token: check, state: "blocked", last: "none", count: 2,
              sources: pair.sources.map { var row = $0; row.detail = expiredSource; return row })
            guard expiredSource.valid, expiredSource.needsRenewal, expiredSourceReport.valid,
              (try? expiredSourceReport.privateOverride(["S001"])) == nil,
              (try? expiredSourceReport.privateOverride(["S001"], through: limit)) == nil,
              expiredSourceReport.allows("screen", target: "S001", note: termsText)
            else { throw ReviewError("A renewal must use the detailed path.") }
            let unlimited = try eligible.privateOverride(["S001","S002"])
            guard unlimited.count == 2, eligible.allowsBatch(unlimited),
              unlimited.allSatisfy({ $0.note.contains("perpetual") && $0.note.contains("Producer override") }),
              overrides.allSatisfy({ !$0.note.contains("perpetual") }),
              (try? evidenceReport.privateOverride(["S002"])) == nil,
              (try? eligible.privateOverride(["S001","S003"])) == nil,
              pair.allowsBatch(overrides), overrides.map(\.target) == ["S001","S002"],
              overrides.allSatisfy({ $0.operation == "screen" && $0.note.contains("Producer override") && $0.note.contains("Museum") }),
              (try? eligible.privateOverride(["S001","S003"], through: limit)) == nil,
              (try? eligible.privateOverride(["S001"], through: .distantPast)) == nil,
              (try? report.privateOverride(["S002"], through: limit)) == nil,
              (try? rightsHeld.privateOverride(["S002"], through: limit)) == nil
            else { throw ReviewError("Invalid producer override.") }
            guard rightsHeld.valid, rightsHeld.openChoices.isEmpty, rightsHeld.progress.contains("Production checks"),
              report.openChoices.count == 3, rightsHeld.allows("screen", target: "S002", note: termsText),
              !report.allows("screen", target: "S002", note: termsText),
              !rightsHeld.allows("screen", target: "visual", note: termsText),
              !rightsHeld.allows("screen", target: "S002", note: "Just an attribution")
            else { throw ReviewError("Invalid producer routing.") }
            guard report.valid, report.allows("credit", target: "S002", note: "Museum"),
              !report.allows("credit", target: "all", note: "Museum"),
              !report.allows("credit", target: "S002", note: "{markup}"),
              !report.allows("authorize", target: "S002", note: "Yes"),
              !report.allows("own", target: "S002", note: "OK"),
              report.allows("verify", target: "S002", note: "Check"),
              report.allows("remove", target: "S002", note: "Cut"),
              !RightsChecklist.Detail.clean("file:///secret") else { throw ReviewError("Unsafe rights action.") }
            let creditChoice = RightsChecklist.Decision(target: "S002", operation: "credit", note: "Museum")
            let evidenceChoice = RightsChecklist.Decision(target: "S003", operation: "evidence", note: "Example catalog")
            let visualChoice = RightsChecklist.Decision(target: "visual", operation: "replace", note: "Find cleared sources")
            let refreshChoice = RightsChecklist.Decision(target: "all", operation: "refresh", note: "Refresh")
            guard report.allowsBatch([creditChoice, evidenceChoice]), !report.allowsBatch([creditChoice, creditChoice]),
              !report.allowsBatch([creditChoice, visualChoice]), !report.allowsBatch([creditChoice, refreshChoice]),
              !report.allowsBatch([]), !report.overlaps("S002", "S004"), report.overlaps("visual", "S003"),
              report.overlaps("unknown", "S002") else { throw ReviewError("Unsafe rights batch.") }
            guard checklist.valid, checklist.accepts("voice"), !checklist.accepts("S002"),
              (try? resolveRights(reference, check, target: "all", operation: "replace", note: "Choose another")) == nil
            else { throw ReviewError("Unbound rights action.") }
            let quote = RecordingEstimate(token: priority, state: "ready", credits: 10, reserved: 8,
              limit: 0, numbers: [1], preserved: [])
            enabled = DeskAssignment(token: priority, state: .ready, cues: [.init(number: 1, state: .source)],
              code: String(priority.prefix(12)).uppercased())
            enabled.mobile = AudioDeskOffer(token: priority, sha256: "",
              lines: [.init(number: 1, role: "Reader", text: "Example", take: nil, flags: 0)],
              questions: [:], frames: 0, fps: 0)
            var recording = DeskStep(kind: .recordings, key: nil, claims: nil, checked: nil, ok: nil)
            recording.assignment = enabled
            func lane(_ state: String, _ rights: RightsChecklist? = nil) -> DeskActivity.Display {
              recording.assignment?.generation = RecordingEstimate(token: priority, state: state, credits: 10,
                reserved: 8, limit: 0, numbers: [1], preserved: [], rights: rights)
              return recording.handoff(paired: true)
            }
            guard recording.handoff(paired: true) == .review, recording.handoff(paired: false) == .access,
              lane("running") == .running, lane("queued") == .queued, lane("held") == .stalled,
              lane("ready") == .review, lane("requested") == .production,
              lane("requested", report) == .review, lane("requested", rightsHeld) == .stalled,
              recording.handoff(paired: true, submitted: true) == .sent
            else { throw ReviewError("A production check was confused with a reviewer decision.") }
            var mixedJob = recording
            mixedJob.assignment = DeskAssignment(token: priority, state: .ready,
              cues: [.init(number: 1, state: .source), .init(number: 2, state: .fits)],
              code: String(priority.prefix(12)).uppercased(),
              mobile: AudioDeskOffer(token: priority, sha256: check,
                lines: [.init(number: 1, role: "Reader", text: "Missing", take: nil, flags: 0),
                        .init(number: 2, role: "Reader", text: "Existing", take: check, flags: 0)],
                questions: [:], frames: 0, fps: 0), generation: quote)
            guard mixedJob.assignment?.valid(for: .recordings) == true,
              mixedJob.handoff(paired: false, generationAllowed: true) == .review,
              mixedJob.handoff(paired: true, generationAllowed: false) == .review,
              mixedJob.handoff(paired: false, generationAllowed: false) == .access
            else { throw ReviewError("Recording and generation roles must be independent.") }
            var retry = RecordingEstimate(token: priority, state: "held", credits: 10, reserved: 10,
              limit: 0, numbers: [1], preserved: [], recovery: .init(token:check,kind:"rate",missing:[1],cost:10))
            var capped = quote
            capped.ceiling = 0
            var mixed = retry
            mixed.ceiling = 12
            var hold = retry
            hold.recovery = nil
            hold.ceiling = 0
            guard !capped.valid(enabled), !capped.mayApprove, !mixed.valid(enabled),
              hold.valid(enabled), !hold.mayApprove
            else { throw ReviewError("Episode cap allowed an order or interfered with a valid hold.") }
            guard retry.valid(enabled) else { throw ReviewError("Missing retry.") }
            let beforeRouting = doc
            recording.assignment?.generation = retry
            doc?.steps = [reference.id: recording]
            notes.append(DeskEvent(version: 1, library: d.id, id: "saved-recovery", author: Self.author,
              item: reference.id, action: "note", text: "Request", revision: reference.revision,
              parent: nil, created: 1000, anchor: ["recoverV1": check], attachments: []))
            guard productionPhase(reference, at: sampleTime) == .sent else { throw ReviewError("Repeated recovery.") }
            notes.removeLast()
            for (state, delay) in [("running", 300.0), ("queued", 600.0)] {
              _ = lane(state)
              doc?.steps = [reference.id: recording]
              let expired = sampleTime.addingTimeInterval(delay)
              guard productionPhase(reference, at: sampleTime) == (state == "running" ? .running : .queued),
                productionPhase(reference, at: expired) == (state == "running" ? .running : .queued)
              else { throw ReviewError("Clock changed generation status.") }
            }
            doc = beforeRouting
            retry.recovery = .init(token:check,kind:"rate",missing:[2],cost:11)
            guard !retry.valid(enabled) else { throw ReviewError("Invalid retry.") }
            // Complete the prior signed send before replacing its synthetic index.
            for _ in 0..<300 where busy || scheduledSends > 0 {
              try await Task.sleep(for: .milliseconds(100))
            }
            guard !busy, scheduledSends == 0 else { throw ReviewError("Pending fixture feedback.") }
            enabled.generation = RecordingEstimate(token: priority, state: "requested", credits: 10, reserved: 8,
              limit: 0, numbers: [1], preserved: [], rights: report)
            updated.steps = [reference.id: DeskStep(kind: .recordings, key: check, claims: nil,
              checked: 1000, ok: true, assignment: enabled)]
            try JSONEncoder().encode(updated).write(to: index)
            await sync()
            let countBeforeRights = notes.count
            guard (try? resolveRightsBatch(reference, priority, decisions: [creditChoice])) == nil,
              (try? resolveRightsBatch(reference, check, decisions: [creditChoice, visualChoice])) == nil
            else { throw ReviewError("Accepted stale or overlapping sources.") }
            try resolveRightsBatch(reference, check, decisions: [creditChoice, evidenceChoice])
            guard notes.count == countBeforeRights + 1, notes.first?.anchor["rightsV2"] == check,
              pendingRights(reference, check) == ["S002","S003"], productionPhase(reference, at: sampleTime) == .sent,
              rightsStatus(reference, token: check)?.contains("awaiting receipt") == true,
              rightsStatus(reference, token: priority) == nil,
              rightsStatus(row, token: check) == nil,
              (try? resolveRightsBatch(reference, check, decisions: [creditChoice])) == nil
            else { throw ReviewError("Split or repeated source instructions.") }
            await Task.yield()
            for _ in 0..<80 where busy { try await Task.sleep(for: .milliseconds(90)) }
            enabled.generation = quote
            updated.steps = [reference.id: DeskStep(kind: .recordings, key: check, claims: nil,
              checked: 1000, ok: true, assignment: enabled)]
            try JSONEncoder().encode(updated).write(to: index)
            await sync()
            guard (try? respondToEstimate(reference, quote, limit: 17)) == nil else {
              throw ReviewError("Underfunded episode limit.")
            }
            try respondToEstimate(reference, quote, limit: 18)
            guard sentEstimate(reference, quote), (try? respondToEstimate(reference, quote, limit: nil)) == nil
            else { throw ReviewError("Duplicate generation approval.") }
            for _ in 0..<80 where busy { try await Task.sleep(for: .milliseconds(90)) }
            setBackground(true)
            guard backgroundEnabled else { throw ReviewError("Missing background access.") }
            let fixture = DeskDrive.network
            try checkDriveMediaRepair()
            let binding = DriveLibrary(drive: DeskDrive(client: "test", folder: "selected", refresh: "test"),
              writable: true, replyID: "slot")
            guard !DriveLibrary.validID("../elsewhere"), !DriveLibrary.reviewName("secret.wav"),
              !DriveLibrary.feedbackName("../phone-feedback.json"), let original = autoLink else {
              throw ReviewError("Invalid Drive identifiers.")
            }
            let replyFile = "phone-feedback.json"
            let packet = try Data(contentsOf: output)
            let sampleFiles = [replyFile: packet, "production.json": try Data(contentsOf: index),
                               listening.filename: audioFixture]
            await fixture.set(sampleFiles)
            let found = try await binding.discover()
            guard found.map({ $0.id }) == ["selected"] else { throw ReviewError("Drive library discovery failed.") }
            try FileManager.default.removeItem(at: clip)
            // A system download can finish after the process exits. The new listing
            // still has to match, and even a matching cache key cannot bypass SHA.
            let transfers = DriveTransfers.shared
            let remoteID = DeskStore.hash(Data(listening.filename.utf8))
            let url = URL(string: DeskDrive.api + "/" + remoteID + "?alt=media&supportsAllDrives=true")!
            let key = transfers.downloadKey(url, library: d.id, checksum: listening.sha256)
            let staged = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try second.write(to: staged)
            try transfers.quarantine(staged, key: key)
            guard (try? await binding.audio(listening, root: root)) == nil,
              !FileManager.default.fileExists(atPath: clip.path)
            else { throw ReviewError("Unverified background download installed.") }
            try await binding.audio(listening, root: root)
            try ReviewAudioFiles.cached(listening, root: root)
            let blank = try JSONSerialization.data(withJSONObject: ["format":"feedback-v1", "library":d.id, "slot":original.slot])
            let beforeWrite = outgoing
            await fixture.set([replyFile:blank], conflict:true)
            let api = try await binding.session()
            guard let choice = try await api.list(native:true)[replyFile] else { throw ReviewError("Invalid return file.") }
            let checked = try await binding.checkReturn(choice, api:api, doc:updated, previous:original)
            guard binding.replyName == nil, checked.replyName == replyFile, checked.replySlot == original.slot,
              await fixture.updates == 0 else { throw ReviewError("Invalid return file.") }
            guard (try? await binding.send(updated, root: root, author: Self.author, link: original)) == nil,
              beforeWrite == outgoing, await fixture.updates == 0 else { throw ReviewError("Drive conflict lost feedback.") }
            await fixture.set([replyFile:blank])
            let saved = try await binding.send(updated, root: root, author: Self.author, link: original)
            _ = try await binding.send(updated, root: root, author: Self.author, link: saved)
            guard let pendingPacket = await fixture.feedback(),
              saved.direct == true, saved.delivered?.isEmpty == false, original.direct != true,
              saved.identifier == original.identifier, saved.bookmark == original.bookmark,
              beforeWrite == outgoing, await fixture.updates == 1 else { throw ReviewError("Drive replay changed the device.") }
            await fixture.set([replyFile:try JSONSerialization.data(withJSONObject:
              ["format":"feedback-v1", "library":d.id, "slot":UUID().uuidString])])
            guard let otherSlot = try await api.list(native:true)[replyFile],
              (try? await binding.checkReturn(otherSlot, api:api, doc:updated, previous:original)) == nil,
              (try? await checked.checkReturn(otherSlot, api:api, doc:updated, previous:nil)) == nil,
              (try? await binding.send(updated, root: root, author: Self.author, link: original)) == nil,
              await fixture.updates == 1 else { throw ReviewError("Drive wrote to another slot.") }
            // The original signed empty slot can reappear with another Drive ID.
            var restored = checked
            restored.replyID = "retired"
            let currentIndex = try DeskStore.bytes(root.appendingPathComponent("production.json"))
            let current = try DeskStore.manifest(currentIndex)
            let recovery = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try LocalReviews.ensureDirectory(recovery)
            defer { try? FileManager.default.removeItem(at: recovery) }
            let emptyReturn = recovery.appendingPathComponent(replyFile)
            try blank.write(to: emptyReturn)
            _ = try FeedbackLink.send(current, from: recovery, author: Self.author, link: saved, staged: emptyReturn)
            let emptySigned = try Data(contentsOf: emptyReturn)
            let prior = [replyFile:emptySigned, "production.json":currentIndex]
            await fixture.set(prior.merging(["other-feedback.json": emptySigned]) { a,_ in a })
            guard (try? await restored.send(current, root: root, author: Self.author, link: saved)) == nil,
              await fixture.updates == 1 else { throw ReviewError("Ambiguous restored feedback file.") }
            await fixture.set([replyFile:blank, "production.json":currentIndex])
            guard (try? await restored.send(current, root: root, author: Self.author, link: saved)) == nil,
              await fixture.updates == 1 else { throw ReviewError("Unsigned replacement accepted.") }
            await fixture.set([replyFile:pendingPacket, "production.json":currentIndex])
            guard (try? await restored.send(current, root: root, author: Self.author, link: saved)) == nil,
              await fixture.updates == 1 else { throw ReviewError("Nonempty replacement accepted.") }
            await fixture.set(prior)
            var revoked = current
            revoked.processingDevices = []
            guard (try? await restored.send(revoked, root: root, author: Self.author, link: saved)) == nil,
              await fixture.updates == 1 else { throw ReviewError("Revoked device recovered a file.") }
            await fixture.set(prior, conflict:true)
            guard (try? await restored.send(current, root: root, author: Self.author, link: saved)) == nil,
              beforeWrite == outgoing, await fixture.updates == 1 else { throw ReviewError("Drive conflict lost feedback.") }
            await fixture.set(prior, loseReply:true)
            let stored = recovery.appendingPathComponent("binding.json")
            try JSONEncoder().encode(restored).write(to: stored)
            guard (try? await restored.send(current, root: root, author: Self.author, link: saved,
              remember: { try JSONEncoder().encode($0).write(to: stored, options: .atomic) },
              authorize: { expected in
                let active = try JSONDecoder().decode(DriveLibrary.self, from: Data(contentsOf: stored))
                guard active.replyID == expected.replyID, active.replyName == expected.replyName else {
                  throw CancellationError()
                }
              })) == nil, await fixture.updates == 2, beforeWrite == outgoing
            else { throw ReviewError("Drive conflict lost feedback.") }
            let resumed = try JSONDecoder().decode(DriveLibrary.self, from: Data(contentsOf: stored))
            guard resumed.replyID == "slot", resumed.replyName == replyFile else { throw ReviewError("Invalid return file.") }
            let recovered = try await resumed.send(current, root: root, author: Self.author, link: saved)
            guard recovered.identifier == original.identifier, beforeWrite == outgoing,
              recovered.delivered == saved.delivered, await fixture.updates == 2 else {
              throw ReviewError("Restoring the return file changed the device.")
            }
            try await checkDriveResume(checked, doc: current, blank: blank, expected: recovered)
            await fixture.set([listening.filename:second])
            guard (try? await binding.audio(listening, root: root)) == nil else { throw ReviewError("Wrong Drive audio accepted.") }
            await fixture.set(sampleFiles)
            try audioFixture.write(to: staged)
            try transfers.quarantine(staged, key: key)
            try FileManager.default.removeItem(at: clip)
            try await binding.audio(listening, root: root)
            try ReviewAudioFiles.cached(listening, root: root)
            setBackground(false)
            try audioFixture.write(to: staged)
            guard (try? transfers.quarantine(staged, key: key)) == nil else {
              throw ReviewError("Retained a download after opting out.")
            }
            let episodeKey = key + ".episode"
            let marker = URL.cachesDirectory.appendingPathComponent("DriveTransfers")
              .appendingPathComponent(episodeKey + ".request")
            try Data("42".utf8).write(to: marker)
            guard (try? transfers.quarantine(staged, key: episodeKey, taskID: 41)) == nil else {
              throw ReviewError("An old task used a newer download request.")
            }
            transfers.cancel(library: d.id)
            guard (try? transfers.quarantine(staged, key: episodeKey, taskID: 42)) == nil else {
              throw ReviewError("A disconnected request kept its download.")
            }
            try Data("43".utf8).write(to: marker)
            try transfers.quarantine(staged, key: episodeKey, taskID: 43)
            try FileManager.default.removeItem(at: clip)
            try await binding.audio(listening, root: root)
            guard !FileManager.default.fileExists(atPath: marker.path),
              try Data(contentsOf: clip) == audioFixture else {
              throw ReviewError("A matching background completion was lost.")
            }
            try FileManager.default.removeItem(at: clip)
            var allowed = true
            do {
              try await binding.audio(listening, root: root, current: { allowed }) { step in
                if step == .finding { allowed = false }
              }
              throw ReviewError("Revoked assignment was downloaded.")
            } catch let failure as ReviewError {
              guard !allowed, failure.localizedDescription.contains("assignment changed"),
                !FileManager.default.fileExists(atPath: clip.path) else { throw failure }
            }
            var stages = [EpisodeProgress]()
            try await binding.audio(listening, root: root, report: { stages.append($0) })
            guard !backgroundEnabled, stages.contains(.download(Int64(audioFixture.count))),
              stages.contains(.bytes(Int64(audioFixture.count))), stages.last == .checking,
              try Data(contentsOf: clip) == audioFixture else {
              throw ReviewError("Requested episode depended on periodic refresh or lost progress.")
            }
            try await checkTransferScope(d.id, binding: binding, bytes: second)
            let blob = DeskStore.hash(second) + ".wav"
            let sound = DeskItem(id: "sound", subject: "sound", title: "Sample", kind: "audio",
              show: "", season: "", episode: "", details: "", revision: 1, refs: [], blocks: [],
              questions: nil, decisionMode: nil, media: [.init(file: blob, label: "Sample")], reviewAccess: nil)
            let expanded = DeskManifest(work: updated.work, acknowledgments: updated.acknowledgments,
              processingDevices: updated.processingDevices, version: d.version, id: d.id, title: d.title,
              items: updated.items + [sound])
            try JSONEncoder().encode(expanded).write(to: library.appendingPathComponent("production.json"))
            try second.write(to: library.appendingPathComponent(blob))
            try FileManager.default.removeItem(at: file(blob))
            await Task.yield()
            for _ in 0..<200 where busy { try await Task.sleep(for: .milliseconds(100)) }
            guard !busy else { throw ReviewError("Earlier feedback sync did not finish.") }
            await sync(libraryFolder: library)
            let before = path
            await open(sound, navigate: false)
            guard available(sound), path == before, self.paired, missing == nil,
              ReviewLibraryFolder.startingLocation(d.id)?.lastPathComponent == library.lastPathComponent
            else { throw ReviewError(error ?? "Keep offline lost its folder grant.") }
            try FileManager.default.removeItem(at: file(blob))
            await open(sound)
            guard available(sound), path.last == sound.id, missing == nil else {
              throw ReviewError("Review media required a second picker.")
            }
            try await checkBackgroundAudio()
            let beforeDispatch = doc
            let pictureKey = String(repeating: "d", count: 64)
            let badDispatch = try JSONSerialization.data(withJSONObject: [
              "key":pictureKey, "state":"ready", "shots":7, "path":"private"
            ])
            guard (try? JSONDecoder().decode(PictureDispatch.self, from: badDispatch)) == nil
              else { throw ReviewError("Unexpected dispatch fields.") }
            var picture = expanded
            picture.pictureDispatch = [reference.id: .init(key: pictureKey, state: .ready, shots: 7)]
            doc = try DeskStore.manifest(JSONEncoder().encode(picture))
            guard (try? dispatchPicture(reference, key: pictureKey)) == nil else { throw ReviewError("Unprivileged dispatch.") }
            doc?.administration = DeskAdministration(token: check, admins: [link.identifier], scopes: [],
              members: [.init(id: link.identifier, user: "Tester", label: "Device", enabled: true,
                              owner: true, rules: [:], research: [])], limits: [:], history: [])
            let producer = DeskItem(id: "technical", subject: "technical", title: "Review timing", kind: "direction",
              show: reference.show, season: reference.season, episode: reference.episode, details: "", revision: reference.revision,
              refs: [], blocks: [.init(id: "line", text: "Check timing")], questions: [.init(id: "check", text: "Reviewed?")],
              decisionMode: .stage, media: [], reviewAccess: nil)
            var assigned = DeskManifest(administration: doc?.administration, producerStages: [producer.id: [link.identifier]],
              work: [.init(item: producer.id, label: "Review", state: .action)], acknowledgments: nil,
              processingDevices: [link.identifier], version: d.version, id: d.id, title: d.title, items: [producer])
            try checkCheckpoints(assigned)
            let previousDoc = doc
            let recoveryKey = String(repeating: "b", count: 64)
            assigned.productionRecovery = DeskRecovery(token: recoveryKey, state: .ready, checked: 0, shows: 0, failed: 0)
            doc = try DeskStore.manifest(JSONEncoder().encode(assigned))
            doc?.processingDevices = []
            guard !canRecoverProduction, (try? requestRecovery(recoveryKey)) == nil else { throw ReviewError("Recovery without pairing scope.") }
            doc = assigned
            guard canRecoverProduction, (try? requestRecovery("stale")) == nil else { throw ReviewError("Stale recovery.") }
            try requestRecovery(recoveryKey)
            guard recoveryPending(recoveryKey), (try? requestRecovery(recoveryKey)) == nil else { throw ReviewError("Repeated recovery.") }
            let recoveryFile = file("event-" + notes[0].id + ".json")
            notes.removeFirst()
            notes.insert(try DeskStore.event(Data(contentsOf: recoveryFile), assigned), at: 0)
            guard recoveryPending(recoveryKey) else { throw ReviewError("Lost pending recovery on reload.") }
            assigned.productionRecovery = DeskRecovery(token: String(repeating: "c", count: 64),
              state: .checked, checked: 42, shows: 1, failed: 0)
            doc = try DeskStore.manifest(JSONEncoder().encode(assigned))
            guard !recoveryPending(assigned.productionRecovery!.token), (try? requestRecovery(recoveryKey)) == nil
            else { throw ReviewError("Completed recovery remained active.") }
            try FileManager.default.removeItem(at: recoveryFile)
            notes.removeFirst()
            assigned.productionRecovery = nil
            doc = previousDoc
            assigned.administration = DeskAdministration(token: check, admins: [link.identifier],
              scopes: [.init(id:"series", title: producer.show)],
              members: [.init(id: link.identifier, user: "Tester", label: "Device", enabled: true,
                owner: true, rules: ["series":["producer":true]], research: [])], limits: [:], history: [])
            doc = try DeskStore.manifest(JSONEncoder().encode(assigned))
            doc?.producerStages = nil
            guard decisionRestricted(producer) else { throw ReviewError("Research access was inferred.") }
            doc = assigned
            doc?.processingDevices = []
            guard decisionRestricted(producer) else { throw ReviewError("Missing pairing allowed a decision.") }
            doc = assigned
            let playback = ["file":"compare.m4a", "seconds":"21", "layer":"0", "opacity":"1", "x":"0", "y":"0"]
            let mode = DeskItem.DecisionMode.stage
            for context in [playback, ["file":"clip.mp4"], ["block":"line", "quote":"Check timing"],
                            ["camera":"1", "object":"2", "point":"3", "hidden":"4", "seconds":"5"]] {
              let pass = try mode.submission("pass", reviewed: true, comment: "", anchor: context)
              let hold = try mode.submission("notes", reviewed: true, comment: "Keep the pause", anchor: context)
              guard pass.anchor == ["reviewed":"stage-v1","decision":"pass"],
                hold.anchor["note"] == "Keep the pause", hold.anchor["decision"] == "notes",
                context.allSatisfy({ hold.anchor[$0.key] == $0.value })
              else { throw ReviewError("Position changed a decision or disappeared from feedback.") }
            }
            let marked = try mode.submission("pass", reviewed: true, comment: "", anchor: ["marks":"annotation"])
            guard (try? add(producer, action: "decision", text: marked.text, anchor: marked.anchor)) == nil
            else { throw ReviewError("An annotated pass must be rejected.") }
            let clean = try mode.submission("pass", reviewed: true, comment: "", anchor: playback)
            guard decisionStatus(producer) == nil, clean.anchor == ["reviewed":"stage-v1", "decision":"pass"],
              (try? add(producer, action: "decision", text: clean.text, anchor: clean.anchor, attachments: [check + ".m4a"])) == nil
            else { throw ReviewError("The assigned producer must be able to decide without research access.") }
            try add(producer, action: "decision", text: clean.text, anchor: clean.anchor)
            guard let vote = notes.first, vote.item == producer.id, decisionStatus(producer) != nil
            else { throw ReviewError("Producer save did not retire the action.") }
            try checkStageNavigation(assigned, producer, vote)
            try FileManager.default.removeItem(at: file("event-"+vote.id+".json"))
            notes.removeFirst()
            doc?.producerStages = [producer.id: []]
            guard decisionRestricted(producer) else { throw ReviewError("Unassigned producer could decide.") }
            assigned.producerStages = [producer.id: ["unknown"]]
            guard (try? DeskStore.manifest(JSONEncoder().encode(assigned))) == nil else { throw ReviewError("Unknown producer.") }
            doc = previousDoc
            guard (try? dispatchPicture(reference, key: priority)) == nil else { throw ReviewError("Stale dispatch.") }
            try dispatchPicture(reference, key: pictureKey)
            guard pictureEvent(reference, key: pictureKey)?.anchor == ["pictureDispatchV1":pictureKey],
              (try? dispatchPicture(reference, key: pictureKey)) == nil else { throw ReviewError("Duplicate dispatch.") }
            doc?.pictureDispatch = [reference.id: .init(key: priority, state: .failed, shots: 7)]
            guard pictureEvent(reference, key: priority) == nil,
              doc?.pictureDispatch?[reference.id]?.actionable == true,
              (try? dispatchPicture(reference, key: pictureKey)) == nil else { throw ReviewError("Stale dispatch retry.") }
            doc?.pictureDispatch = [reference.id: .init(key: priority, state: .complete, shots: 7)]
            guard (try? dispatchPicture(reference, key: priority)) == nil else { throw ReviewError("Repeated completed dispatch.") }
            let board = DeskItem(id: "board", subject: "board", title: "Storyboard", kind: "cut",
              show: reference.show, season: reference.season, episode: reference.episode, details: "",
              revision: reference.revision, refs: [reference.id], blocks: [], questions: nil,
              decisionMode: nil, media: [.init(file: check + ".mp4", label: "Review")], reviewAccess: nil)
            let missing = ProductionWork(kind: .archive, state: .prepared, due: 2000, found: 0, unmatched: 7)
            let some = ProductionWork(kind: .archive, state: .prepared, due: 2000, found: 1, unmatched: 6)
            let all = ProductionWork(kind: .archive, state: .prepared, due: 2000, found: 7, unmatched: 0)
            let casting = ProductionWork(kind: .casting, state: .overdue, due: 2000, found: 0, unmatched: 7)
            var pending = missing
            pending.raised = 1000
            guard missing.button == "Request recording estimate", missing.archiveDetail.contains("7 lines"),
                some.button == "Request takes and estimate", all.button == "Request take review",
                casting.archiveDetail.contains("7"), casting.button == "Request casting review", pending.button == "Escalate to production",
                missing.validInventory, !ProductionWork(kind: .mix, state: .prepared, due: 2000, found: 0).validInventory
            else { throw ReviewError("Recording handoff misrouted.") }
            let beforeArchive = doc
            doc?.productionWork = [reference.id: ProductionWork(kind: .archive, state: .prepared,
              due: 2000, key: pictureKey, found: 0, unmatched: 7)]
            doc?.steps = [reference.id:comparison]
            guard currentWork(reference)?.button == "Request recording estimate",
              (try? requestWork(reference, key: priority)) == nil,
              !ProductionWork.Motion(shots: 7, briefs: 0, references: 0, prompts: 0, clips: 0).valid(-1,7)
            else { throw ReviewError("Accepted invalid recording key or shot totals.") }
            doc?.productionWork?[reference.id] = ProductionWork(kind: .archive, state: .prepared, due: 2000,
              key: priority, found: 7, unmatched: 0)
            guard currentWork(reference)?.button == "Request take review",
              (try? requestWork(reference, key: pictureKey)) == nil else { throw ReviewError("Old search key replayed.") }
            doc?.steps?[reference.id]?.assignment?.scriptHold = true
            guard currentWork(reference) == nil, (try? requestWork(reference,key:priority)) == nil
            else { throw ReviewError("Script hold must suppress the recording search.") }
            doc?.steps?[reference.id]?.assignment?.scriptHold = nil
            doc?.steps?[reference.id]?.assignment?.mobile = extra
            guard currentWork(reference) == nil, (try? requestWork(reference,key:priority)) == nil
            else { throw ReviewError("A mobile offer must retire the earlier archive action.") }
            doc = beforeArchive
            let work = ProductionWork(kind: .scenes, state: .prepared, due: 2000, key: pictureKey, preview: board.id)
            var withBoard = DeskManifest(productionWork: [reference.id:work],
              pictureDispatch: doc?.pictureDispatch, administration: doc?.administration,
              work: (picture.work ?? []) + [DeskRequest(item: board.id, label: "Watch", state: .library)],
              acknowledgments: picture.acknowledgments, processingDevices: picture.processingDevices, version: d.version, id: d.id, title: d.title,
              items: picture.items + [board])
            doc = try DeskStore.manifest(JSONEncoder().encode(withBoard))
            let savedNotes = notes
            func boardVote(_ file: String, _ revision: Int, _ decision: String) -> DeskEvent {
              DeskEvent(version: 1, library: d.id, id: UUID().uuidString, author: Self.author, item: board.id,
                action: "decision", text: "Review", revision: revision, parent: nil, created: 1,
                anchor: ["decision": decision, "file": file], attachments: [])
            }
            notes += [boardVote("different.mp4", board.revision, "pass"), boardVote(board.media[0].file, board.revision + 1, "pass")]
            guard storyboardReview(reference) == nil else { throw ReviewError("Inherited an old decision.") }
            for _ in 0..<2 { notes.append(boardVote(board.media[0].file, board.revision, "pass")) }
            guard storyboardReview(reference)?.choice == .pass, storyboardReview(board)?.received == false,
                  decisionStatus(board) == "Storyboard pass saved" else { throw ReviewError("Missing saved storyboard result.") }
            let boardSubmission = notes.last!
            let payload = try JSONEncoder().encode(boardSubmission)
            let eventURL = file("event-\(boardSubmission.id).json")
            let proofURL = file("receipt-\(boardSubmission.id).json")
            try payload.write(to: eventURL)
            let proof = DeskStore.Receipt(event: boardSubmission.id, sha256: DeskStore.hash(payload))
            try DeskStore.acceptReceipt(JSONEncoder().encode(proof), id: boardSubmission.id, in: root)
            guard storyboardReview(board)?.received == false else { throw ReviewError("Receipt became a pass.") }
            try FileManager.default.removeItem(at: proofURL)
            try FileManager.default.removeItem(at: eventURL)
            notes = savedNotes
            var progress = withBoard
            progress.executionV1 = [reference.id: .init(revision: reference.revision, phase: .verify,
              next: "Inspect output", since: 10, due: 20)]
            _ = try DeskStore.manifest(JSONEncoder().encode(progress))
            try checkInspection(progress, reference)
            var malformed = try JSONSerialization.jsonObject(with: JSONEncoder().encode(progress)) as! [String:Any]
            malformed["executionV1"] = NSNull()
            guard (try? DeskStore.manifest(JSONSerialization.data(withJSONObject: malformed))) == nil
            else { throw ReviewError("Null progress accepted.") }
            progress.executionV1?[reference.id]?.revision += 1
            guard (try? DeskStore.manifest(JSONEncoder().encode(progress))) == nil
            else { throw ReviewError("Progress crossed revisions.") }
            withBoard.productionWork?[reference.id]?.boardReview = .pass
            withBoard.productionWork?[reference.id]?.sceneCount = 2
            let extraMotion = Data(#"{"shots":7,"briefs":2,"references":0,"prompts":0,"clips":0,"other":1}"#.utf8)
            guard (try? JSONDecoder().decode(ProductionWork.Motion.self, from: extraMotion)) == nil
            else { throw ReviewError("Accepted unknown motion field.") }
            withBoard.productionWork?[reference.id]?.motion = .init(shots: 7, briefs: 2, references: 0, prompts: 0, clips: 0)
            guard withBoard.productionWork?[reference.id]?.button == "Request shot preparation",
              ProductionWork.Motion(shots: 7, briefs: 1, references: 0, prompts: 0, clips: 7).request(2) == "Request scene briefs",
              ProductionWork.Motion(shots: 7, briefs: 2, references: 7, prompts: 7, clips: 0).request(2) == "Request animation estimate",
              ProductionWork.Motion(shots: 7, briefs: 2, references: 7, prompts: 7, clips: 7).request(2) == "Request scene review"
            else { throw ReviewError("Wrong motion prerequisite.") }
            doc = try DeskStore.manifest(JSONEncoder().encode(withBoard))
            try checkShotLink(withBoard, reference, link.identifier, grantStep, priority)
            var references = withBoard
            references.productionWork?[reference.id]?.shotStage = .references
            doc = try DeskStore.manifest(JSONEncoder().encode(references))
            guard let next = currentWork(reference), !next.reviewerAction,
                  next.productionTask == "Shot instructions passed · Production to prepare references",
                  next.button == "Follow up with production",
                  productionPhase(reference, at: Date(timeIntervalSince1970: 1999)) == .production,
                  productionPhase(reference, at: Date(timeIntervalSince1970: 2001)) == .production
            else { throw ReviewError("Shot approval repeated the completed preparation.") }
            references.productionWork?[reference.id]?.shotStage = .changes
            guard references.productionWork?[reference.id]?.productionTask.contains("Production to revise") == true
            else { throw ReviewError("Feedback counted as a pass.") }
            references.productionWork?[reference.id]?.shotStage = .review
            guard (try? DeskStore.manifest(JSONEncoder().encode(references))) == nil
            else { throw ReviewError("Missing shot review accepted.") }
            doc = try DeskStore.manifest(JSONEncoder().encode(withBoard))
            doc?.productionWork?[reference.id]?.key = priority
            doc?.productionWork?[reference.id]?.motion = .init(shots: 7, briefs: 2, references: 7, prompts: 7, clips: 0)
            guard (try? requestWork(reference, key:pictureKey)) == nil else { throw ReviewError("Stale shot request.") }
            doc?.productionWork?[reference.id]?.motion = nil
            doc?.productionWork?[reference.id]?.boardReview = .rework
            guard productionPhase(reference, at:Date(timeIntervalSince1970:1500)) == .review
            else { throw ReviewError("Missing storyboard feedback action.") }
            try checkBoardHandoff(reference, priority)
            doc = try DeskStore.manifest(JSONEncoder().encode(withBoard))
            guard storyboardReview(reference)?.received == true, decisionStatus(board) == "Storyboard passed" else {
              throw ReviewError("Missing published result.")
            }
            notes.append(boardVote(board.media[0].file, board.revision, "rework"))
            guard storyboardReview(reference)?.choice == .conflict else { throw ReviewError("Ignored conflicting decision.") }
            notes = savedNotes
            doc?.productionWork?[reference.id] = ProductionWork(kind: .scenes, state: .open, due: 2000, key: pictureKey, preview: board.id)
            guard (try? requestWork(reference, key: pictureKey)) == nil else { throw ReviewError("Repeated scene planning.") }
            doc = try DeskStore.manifest(JSONEncoder().encode(withBoard))
            guard doc?.preview(for: reference) == board,
                  productionPhase(reference, at: Date(timeIntervalSince1970: 1999)) == .review,
                  productionPhase(reference, at: Date(timeIntervalSince1970: 2001)) == .review,
                  currentWork(reference)?.productionTask == "References and shot instructions pending",
                  !ProductionWork(kind: .inspect, state: .claimed, due: 2000, raised: 100).validHistory,
                  !ProductionWork(kind: .inspect, state: .open, due: 2000, key: pictureKey).reviewerAction,
                  ProductionWork(kind: .inspect, state: .claimed, due: 2000, openedAt: 35, acceptedAt: 36, requestedAt: 35).validHistory,
                  !ProductionWork(kind: .inspect, state: .claimed, due: 2000, openedAt: 35, acceptedAt: 36, requestedAt: 37).validHistory,
                  !ProductionWork(kind: .inspect, state: .claimed, due: 2000, openedAt: 35, acceptedAt: 34).validHistory,
                  !ProductionWork(kind: .scenes, state: .overdue, due: 2000, key: pictureKey, boardReview: .pass, openedAt: 35, acceptedAt: 36).reviewerAction,
                  !ProductionWork(kind: .scenes, state: .overdue, due: 2000, key: pictureKey, boardReview: .pass, raised: 1800).reviewerAction,
                  (try? requestWork(reference, key: priority)) == nil
            else { throw ReviewError("Wrong storyboard, deadline or work request.") }
            guard (try? requestWork(reference, key: pictureKey, approvingCopy: true)) == nil
            else { throw ReviewError("Copy permission reused for a different task.") }
            try requestWork(reference, key: pictureKey)
            guard workEvent(reference, key: pictureKey) != nil,
              productionPhase(reference, at: Date(timeIntervalSince1970: 2001)) == .sent,
              (try? requestWork(reference, key: pictureKey)) == nil
            else { throw ReviewError("Duplicate production task.") }
            withBoard.productionWork?[reference.id]?.preview = sound.id
            guard (try? DeskStore.manifest(JSONEncoder().encode(withBoard))) == nil
            else { throw ReviewError("Accepted a different preview.") }
            withBoard.productionWork?[reference.id] = ProductionWork(kind: .mix, state: .failed,
              due: 2100, overrunCue: "C-E01-S02-003", timingCheck: .picture, affectedLines: 8, raised: 1900)
            doc = try DeskStore.manifest(JSONEncoder().encode(withBoard))
            guard productionPhase(reference, at: Date(timeIntervalSince1970: 2000)) == .stalled,
                  productionPhase(reference, at: Date(timeIntervalSince1970: 2100)) == .stalled
            else { throw ReviewError("Escalation and deadline confused.") }
            withBoard.productionWork?[reference.id]?.overrunCue = "private log"
            guard (try? DeskStore.manifest(JSONEncoder().encode(withBoard))) == nil
            else { throw ReviewError("Accepted private log text.") }
            withBoard.productionWork?[reference.id] = ProductionWork(kind: .preview, state: .open,
              due: 2100, key: priority)
            doc = try DeskStore.manifest(JSONEncoder().encode(withBoard))
            guard (try? requestWork(reference, key: priority)) == nil,
              (try? requestWork(board, key: priority, approvingCopy: true)) == nil
            else { throw ReviewError("Missing storyboard permission or stale row.") }
            try requestWork(reference, key: priority, approvingCopy: true)
            let cache = docs.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: cache) }
            let movie = cache.appendingPathComponent(board.media[0].file)
            for _ in 0..<2 {
              try Data("damaged".utf8).write(to: movie)
              guard try await !DeskStore.cachedBoard(movie.lastPathComponent, in: cache, validate: {}),
                    !FileManager.default.fileExists(atPath: movie.path),
                    try FileManager.default.contentsOfDirectory(atPath: cache.path).count == 1
              else { throw ReviewError("Retry would reuse damaged storyboard.") }
            }
            let good = try Source.identify(cache.appendingPathComponent(".damaged-" + movie.lastPathComponent),
                                           name: "board").sha256 + ".mp4"
            try Data("damaged".utf8).write(to: cache.appendingPathComponent(good))
            guard try await DeskStore.cachedBoard(good, in: cache, validate: {}),
                  try await !DeskStore.cachedBoard(movie.lastPathComponent, in: cache, validate: {}),
                  try FileManager.default.contentsOfDirectory(atPath: cache.path).count == 2
            else { throw ReviewError("Lost valid storyboard or damaged backup.") }
            try Data("replaced".utf8).write(to: movie)
            guard (try? await DeskStore.cachedBoard(movie.lastPathComponent, in: cache,
                    validate: { throw ReviewError("Task changed.") })) == nil,
                  try Data(contentsOf: movie) == Data("replaced".utf8)
            else { throw ReviewError("Changed another task’s cache.") }
            guard (try? await DeskStore.cachedBoard(movie.lastPathComponent, in: cache,
                    validate: { try Data("new file".utf8).write(to: movie, options: .atomic) })) == nil,
                  try Data(contentsOf: movie) == Data("new file".utf8)
            else { throw ReviewError("Moved a concurrent replacement.") }
            doc = beforeDispatch
            let editToken = String(repeating: "e", count: 64)
            let editorOffer = AudioDeskOffer(token: editToken, sha256: listening.sha256, lines: [],
              questions: [:], frames: 240, fps: 24)
            var review = action
            review.assignment?.mobile = editorOffer
            doc?.steps = [reference.id: review]
            let moment = PerformanceMark(offer: editToken, cue: 0, ms: 1234)
            let invalidVoice = try save(Data("not audio".utf8), ext: "m4a")
            guard (try? sendPerformance(reference, mark: moment, change: .script, note: "",
                                        attachments: [invalidVoice])) == nil else {
              throw ReviewError("Invalid voice memo accepted.")
            }
            let memo = docs.appendingPathComponent("sample-voice.m4a")
            do {
              let output = try AVAudioFile(forWriting: memo, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 1])
              let silence = AVAudioPCMBuffer(pcmFormat: output.processingFormat, frameCapacity: 22050)!
              silence.frameLength = silence.frameCapacity
              silence.floatChannelData![0].update(repeating: 0, count: 22050)
              try output.write(from: silence)
            }
            let voiceFile = try save(Data(contentsOf: memo), ext: "m4a")
            guard moment.valid(editorOffer), !PerformanceMark(offer: editToken, cue: 0, ms: 10000).valid(editorOffer),
              !PerformanceMark(offer: editToken, cue: 2, ms: 0).valid(editorOffer),
              !PerformanceMark(offer: priority, cue: 0, ms: 0).valid(editorOffer),
              (try? sendPerformance(reference, mark: moment, change: .script, note: "", attachments: [])) == nil
            else { throw ReviewError("Invalid performance target.") }
            try sendPerformance(reference, mark: moment, change: .script, note: "", attachments: [voiceFile])
            guard scriptHeld(reference), performanceNotes(reference, editToken).first?.attachments == [voiceFile],
              performanceNotes(reference, editToken).first?.anchor["ms"] == "1234",
              (try? sendPerformance(reference, mark: moment, change: .script, note: "", attachments: [voiceFile])) == nil,
              (try? add(reference, action: "note", text: "Order", anchor: ["generationV1":priority])) == nil,
              !scriptHeld(sound) else { throw ReviewError("Performance request failed to pause orders.") }
            for option in [PerformanceAction.keep, .reading, .edit] {
              try sendPerformance(reference, mark: moment, change: option, note: "Preserve the pause.", attachments: [])
            }
            guard performanceNotes(reference, editToken).count == 4, scriptHeld(reference) else {
              throw ReviewError("Lost performance notes.")
            }
            doc?.steps = nil
            guard scriptHeld(reference) else { throw ReviewError("A refreshed offer lost the revision hold.") }
            for _ in 0..<300 where busy || scheduledSends > 0 {
              try await Task.sleep(for: .milliseconds(100))
            }
            guard !busy, scheduledSends == 0 else { throw ReviewError("Feedback did not finish sending.") }
          }
          guard (try? add(row, action: "decision", text: approval.text, anchor: approval.anchor)) == nil,
            (try? add(reference, action: "decision", text: "Pass", anchor: [:])) == nil,
            try DeskStore.events(root, d).count == (step == "decisions" ? 1 : 17),
            notes.filter({ $0.anchor["productionWorkV1"] != nil }).count == (step == "decisions" ? 0 : 2),
            notes.filter({ $0.anchor["remoteReviewV1"] != nil }).count == (step == "decisions" ? 0 : 2),
            d.assigned(notes, author: Self.author).isEmpty
          else { throw ReviewError("Duplicate decision, reference vote or stale assignment.") }
        } else if step == "index" {
          await sync(index: source.appendingPathComponent("production.json"))
          guard let d = doc, indexOnly,
            d.assigned(notes, author: Self.author).map(\.id) == ["words-2"],
            let item = d.items.first(where: { $0.id == "words-2" })
          else {
            throw ReviewError(error ?? "Assignments or index missing.")
          }
          let key = "folder." + d.id
          UserDefaults.standard.set(Data([1]), forKey: key)
          let conflict = try? await readIndex(source.appendingPathComponent("production.json"), expected: d.id, reuse: true)
          UserDefaults.standard.removeObject(forKey: key)
          guard conflict == nil else { throw ReviewError("Cached index bypassed a conflicting folder.") }
          let local = file("production.json")
          let age = Date(timeIntervalSince1970: 1234)
          try FileManager.default.setAttributes([.modificationDate: age], ofItemAtPath: local.path)
          for delay in [90, 180, 300, 300] {
            await sync(quiet: true)
            guard pollSeconds == delay,
              try local.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate == age
            else { throw ReviewError("Idle sync rewrote the index or failed to back off.") }
          }
          await sync()
          guard pollSeconds == 45 else { throw ReviewError("Manual refresh did not reset polling.") }
          try add(item, action: "decision", text: "Test decision", anchor: ["decision": "pass"])
          guard d.assigned(notes, author: Self.author).isEmpty, outgoing.count == 1 else {
            throw ReviewError("Index-only decision lost.")
          }
        } else if step == "samples" {
          await sync(folder: source)
          guard let d = doc else { throw ReviewError(error ?? "Missing samples.") }
          for row in d.items {
            await sync(request: row.id)
            guard available(row) else { throw ReviewError(error ?? "Missing asset.") }
            switch row.kind {
            case "model":
              let model = DeskModel()
              model.load(file(row.media[0].file))
              guard model.layers.count > 0 else {
                throw ReviewError(model.message ?? "Missing model.")
              }
              model.restore(model.anchor)
              try String(model.layers.count).write(
                to: docs.appendingPathComponent(row.id + ".count"), atomically: true,
                encoding: .utf8)
            case "projection", "audio":
              let stage = DeskStage()
              await stage.install(row.media.map { file($0.file) }, kind: row.kind)
              guard stage.duration > 0 else { throw ReviewError("Media not playable.") }
              if row.kind == "projection" {
                stage.seek(0.5)
                _ = try await stage.snapshot()
                stage.play()
                try await Task.sleep(for: .seconds(1))
                stage.tick()
                guard stage.time > 0.5,
                  abs(stage.a.currentTime().seconds - stage.b.currentTime().seconds) < 0.15
                else { throw ReviewError("Layers did not play together.") }
                stage.pause()
              } else if await ReviewWaveform.peaks(file(row.media[0].file)).isEmpty {
                throw ReviewError("No waveform.")
              }
            case "catalog", "asset":
              for m in row.media where UIImage(contentsOfFile: file(m.file).path) == nil {
                throw ReviewError("Invalid picture")
              }
            case "casting":
              guard let folder = try ProjectArchive.unpackIfPresent(file(row.media[0].file)),
                let name = try FileManager.default.contentsOfDirectory(atPath: folder.path).first(
                  where: { $0.hasSuffix(".otio") })
              else { throw ReviewError("No timeline.") }
              let timeline = try await EditTimeline.read(name, in: folder)
              guard timeline.casting != nil else { throw ReviewError("Missing casting round.") }
            case "story", "direction":
              var fields = ["decision": "pass"]
              for q in row.questions ?? [] {
                fields["answer." + q.id] = "Synthetic transport check only."
              }
              try add(row, action: "decision", text: "Pass", anchor: fields)
              try await Task.sleep(for: .milliseconds(500))
            default: break
            }
          }
          if let target = d.items.first(where: { $0.kind == "model" }) ?? d.items.first {
            await open(target)
          }
        } else if step == "connect" {
          // The smoke script terminates the process between stages.
          let playback = TakePlaybackSettings()
          playback.continuous = true
          playback.nextAfterChoice = true
          await sync(folder: source)
          guard let d = doc, d.id == "example", d.latest.count >= 5 else {
            throw ReviewError(error ?? "No library")
          }
          for row in d.items where !row.media.isEmpty {
            await sync(request: row.id)
            guard available(row) else { throw ReviewError(error ?? "Missing media") }
          }
          guard let shape = d.items.first(where: { $0.kind == "model" }),
            let image = d.items.first(where: { $0.kind == "asset" }),
            let words = d.items.first(where: { $0.id == "words-1" }),
            let png = UIImage(contentsOfFile: file(image.media[0].file).path)
          else { throw ReviewError("Incomplete fixture.") }
          guard let reading = d.items.first(where: { $0.id == "words-2" }),
            reading.readingCopy == "The harbor bell rang.\n\nWe turned around."
          else { throw ReviewError("Reading copy differs from the current script.") }
          let example = """
            {"version":1,"id":"fixture","title":"Scope","items":[{
              "id":"d","subject":"d","revision":1,"title":"Sample","kind":"direction",
              "show":"","season":"","episode":"","details":"","refs":[],"media":[],
              "blocks":[{"id":"L1","text":"Café bell."}],"decisionMode":"draft-v1",
              "questions":[{"id":"story","text":"Story and staging"}]}]}
            """
          let sample = try DeskStore.manifest(Data(example.utf8))
          try checkArchivedForms(sample)
          for invalid in ["null", #""unknown""#] {
            let bad = example.replacingOccurrences(of: #""draft-v1""#, with: invalid)
            guard (try? DeskStore.manifest(Data(bad.utf8))) == nil else {
              throw ReviewError("Accepted an invalid decision mode.")
            }
          }
          guard let mode = sample.items.first?.decisionMode,
            mode.choice("pass", reviewed: false, note: "") == nil,
            mode.choice("pass", reviewed: true, note: "Time it") == "notes",
            mode.choice("pass", reviewed: true, note: "") == "pass",
            mode.choice("check", reviewed: true, note: " ") == nil,
            DeskItem.DecisionMode.stage.choice("check", reviewed: true, note: "No") == nil
          else { throw ReviewError("Incorrect confirmation or notes requirement.") }
          func submit(_ requested: String, _ comment: String, _ anchor: [String: String]) throws -> DeskEvent {
            let value = try mode.submission(requested, reviewed: true, comment: comment, anchor: anchor)
            let result = DeskEvent(
              version: 1, library: "fixture", id: "trial", author: "reader", item: "d",
              action: "decision", text: value.text, revision: 1, parent: nil, created: 1,
              anchor: value.anchor, attachments: [])
            return try DeskStore.event(JSONEncoder().encode(result), sample)
          }
          let annotated = try submit("pass", "  Keep the bell  ", [:])
          let retried = try submit("pass", "", annotated.anchor)
          let selected = try submit("check", "Timing", ["block": "L1", "quote": "Café bell."])
          var prior = selected.anchor
          prior["context"] = "retain"
          let removed = try submit("check", "Timing", DeskItem.DecisionMode.removingPassage(prior))
          guard annotated.anchor["decision"] == "notes", annotated.text == "Keep the bell",
            retried.anchor["note"] == nil, retried.text == "Approve for draft",
            selected.anchor["block"] == "L1", selected.anchor["decision"] == "check",
            removed.anchor["context"] == "retain",
            removed.anchor["block"] == nil, removed.anchor["quote"] == nil
          else { throw ReviewError("The composer changed the decision or passage.") }
          var event = DeskEvent(
            version: 1, library: "fixture", id: "test", author: "reader", item: "d",
            action: "decision", text: "Check timing", revision: 1, parent: nil, created: 1,
            anchor: ["decision": "check", "reviewed": "draft-v1", "note": "Check timing",
              "block": "L1", "quote": "Café bell."], attachments: [])
          func approval(_ text: String, doc: DeskManifest, scope: String, note: String? = nil) throws -> DeskEvent {
            var anchor = ["decision": "pass", "reviewed": scope]
            anchor["note"] = note
            let result = DeskEvent(
              version: 1, library: "fixture", id: "pass", author: "reader", item: "d",
              action: "decision", text: text, revision: 1, parent: nil, created: 1,
              anchor: anchor, attachments: [])
            return try DeskStore.event(JSONEncoder().encode(result), doc)
          }
          let stageDoc = try DeskStore.manifest(Data(
            example.replacingOccurrences(of: "draft-v1", with: "stage-v1").utf8))
          guard try approval(mode.approval, doc: sample, scope: "draft-v1").text == "Approve for draft",
            (try? approval("Check timing", doc: sample, scope: "draft-v1")) == nil,
            try approval("Approve this stage", doc: stageDoc, scope: "stage-v1").text == "Approve this stage",
            (try? approval("Approve for draft", doc: stageDoc, scope: "stage-v1")) == nil,
            (try? approval("Approve this stage", doc: stageDoc, scope: "stage-v1", note: "Wait")) == nil
          else { throw ReviewError("Plain approval must not carry notes.") }
          let valid = try JSONEncoder().encode(event)
          event = try DeskStore.event(valid, sample)
          let stale = String(decoding: valid, as: UTF8.self)
            .replacingOccurrences(of: "Café bell.", with: "The bell stopped.")
          let differentBytes = String(decoding: valid, as: UTF8.self)
            .replacingOccurrences(of: "Café bell.", with: "Cafe\u{301} bell.")
          guard event.anchor["decision"] == "check",
            (try? DeskStore.event(Data(differentBytes.utf8), sample)) == nil,
            (try? DeskStore.event(Data(stale.utf8), sample)) == nil
          else { throw ReviewError("Check the decision scope and original passage.") }
          let scene = DeskModel()
          scene.load(file(shape.media[0].file))
          guard scene.layers.count == 1 else { throw ReviewError(scene.message ?? "Missing mesh.") }
          scene.restore(scene.anchor)
          if let layer = d.items.first(where: { $0.kind == "projection" }) {
            let stage = DeskStage()
            await stage.install(layer.media.map { file($0.file) }, kind: layer.kind)
            guard stage.paired, stage.mode == 2, stage.duration > 0 else {
              throw ReviewError("Projection unavailable.")
            }
            stage.seek(0)
            let frame = try await stage.snapshot()
            guard frame.size.width > 0 else { throw ReviewError("Missing combined shot.") }
            stage.mode = 1
            stage.route()
            guard stage.a.isMuted && !stage.b.isMuted else { throw ReviewError("Wrong layer.") }
          }
          let mark = Mark(
            kind: .oval, ink: .cyan, size: .medium,
            points: [CGPoint(x: 0.1, y: 0.1), CGPoint(x: 0.5, y: 0.5)])
          let name = try save(MarkGeometry.png(png, marks: [mark]), ext: "png")
          guard let permission = image.reviewAccess, permission.access == .unclassified,
            !permission.fixed, words.reviewAccess == nil
          else { throw ReviewError("Incorrect review access snapshot.") }
          try add(
            image, action: "note", text: "Keep this test palette offline",
            anchor: [
              "file": image.media[0].file, "proposedAccess": "local-only",
              "accessAsset": permission.asset, "accessPrevious": permission.previous,
            ],
            attachments: [name])
          try add(
            words, action: "note", text: "Name the bell",
            anchor: ["block": "L1", "quote": words.blocks[0].text])
          for _ in 0..<80 {
            try await Task.sleep(for: .milliseconds(90))
            if !busy { break }
          }
          await sync()
          guard pending == 2, (try DeskStore.events(source, d)).count == 2 else {
            throw ReviewError(error ?? "Expected 2 unacknowledged events.")
          }
        } else if step == "offline" {
          let playback = TakePlaybackSettings()
          guard playback.continuous && playback.nextAfterChoice else { throw ReviewError("Lost playback settings on relaunch.") }
          playback.continuous = false
          guard let d = doc, d.items.allSatisfy(available), pending == 2 else {
            throw ReviewError("Offline cache lost.")
          }
          // Pull and toolbar both use the saved connection, without picking a new folder.
          for _ in 0..<80 where busy { try await Task.sleep(for: .milliseconds(90)) }
          guard !busy else { throw ReviewError("Startup sync still active.") }
          let saved = notes.map(\.id)
          let previousStatus = status
          busy = true
          await sync()
          guard busy, status == previousStatus else { throw ReviewError("Overlapping library refresh.") }
          busy = false
          await sync()
          guard !busy, status == "Offline · retry sync", doc?.id == d.id,
                notes.map(\.id) == saved, pending == 2, d.items.allSatisfy(available)
          else { throw ReviewError("Offline refresh lost cached reviews or pending feedback.") }
          try add(d.items[1], action: "note", text: "Offline review", anchor: ["block": "L2"])
          guard pending == 3 else { throw ReviewError("Lost pending edit") }
        } else if step == "receipt" {
          let playback = TakePlaybackSettings()
          guard !playback.continuous && playback.nextAfterChoice else { throw ReviewError("Playback settings are coupled.") }
          for _ in 0..<80 where busy { try await Task.sleep(for: .milliseconds(90)) }
          await sync(folder: source)
          guard pending == 0, notes.contains(where: { $0.action == "ready" }) else {
            throw ReviewError(error ?? "Receipt not received.")
          }
          if let row = doc?.items.first(where: { $0.id == "words-2" }) { await open(row) }
        } else {
          for _ in 0..<80 where busy { try await Task.sleep(for: .milliseconds(90)) }
          await sync()
          guard !busy, let doc, (try DeskStore.events(source, doc)).count == 3 else {
            throw ReviewError(error ?? "Retry lost.")
          }
        }
        try "PASS \(step) · \(notes.count) events · \(pending) pending".write(
          to: docs.appendingPathComponent(step + ".txt"), atomically: true, encoding: .utf8)
      } catch {
        try? String(describing: error).write(
          to: docs.appendingPathComponent("failed.txt"), atomically: true, encoding: .utf8)
      }
    }
  }
#endif
