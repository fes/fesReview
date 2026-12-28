import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

extension Color {
    static let ink = Color(red: 14 / 255, green: 19 / 255, blue: 25 / 255)
    static let panel = Color(red: 26 / 255, green: 34 / 255, blue: 44 / 255)
    static let accent = Color(red: 66 / 255, green: 191 / 255, blue: 208 / 255)
}

func timecode(_ seconds: Double) -> String {
    let ms = Int((seconds * 1000).rounded())
    return String(format: "%02d:%02d:%02d.%03d", ms / 3_600_000, ms / 60000 % 60, ms / 1000 % 60, ms % 1000)
}

@main
struct FesReviewApp: App {
    @UIApplicationDelegateAdaptor(DeskAppDelegate.self) private var appDelegate
    var body: some Scene {
        WindowGroup {
            LibraryView(desk: appDelegate.desk)
                .preferredColorScheme(.dark)
                .tint(.accent)
        }
    }
}

struct LibraryView: View {
    private struct Choices: Identifiable {
        let directory: URL
        let movies: [String]
        let projects: [String]
        var id: URL { directory }
    }
    @ObservedObject var desk: ProductionDesk
    #if REVIEW_SMOKE
    @State private var showDesk = false
    #else
    @State private var showDesk = true
    #endif
    @State private var player: TimelinePlayer?
    @State private var projectAccess = false
    @State private var choices: Choices?
    @State private var cuts = Cut.recent()
    @State private var session: Session?
    @State private var importing = false
    @State private var loading = false
    @State private var problem: String?
    @State private var remove: Cut?
    @State private var repair: Cut?
    @State private var pendingRepair: Cut?
    @State private var rescue: SharedArchive?
    @State private var fileRequest: FileRequest?
    @State private var package: ReviewPackage?
    @State private var queued: IncomingDocument?
    @State private var projects = ProjectLibrary()
    @State private var showArchived = false
    @State private var deleteProject: ProjectLibrary.Project?
    @State private var deletingProject = false
    @Environment(\.scenePhase) private var phase
    @State private var match: ReviewPackage.Match?
    @State private var unpacking = false
    @State private var openingTimeline = false

    private var openingPackage: Bool {
        unpacking && player == nil && session == nil && package == nil
    }

    var body: some View {
        ZStack {
            Color.ink.ignoresSafeArea()
            if let player {
                ProjectView(p: player, opening: $openingTimeline) { _ in
                    openingTimeline = false
                    if projectAccess { player.project.directory.stopAccessingSecurityScopedResource() }
                    projectAccess = false
                    self.player = nil
                    projects = ProjectLibrary()
                }
            } else if let session {
                ReviewView(session: session) {
                    cuts = Cut.recent()
                    self.session = nil
                }
            } else if deletingProject {
                ProgressView("Deleting local project…")
            } else if (loading || unpacking) && !openingTimeline && !openingPackage {
                ProgressView("Preparing review…")
            } else if let package {
                PackagePreview(package: package) {
                    fileRequest = FileRequest(.movie)
                } close: {
                    self.package = nil
                    cuts = Cut.recent()
                }
            } else {
                library.disabled(loading || unpacking)
            }
        }
        .overlay {
            if openingTimeline || openingPackage {
                OpeningProgress(stage: openingPackage ? "Opening package…" :
                    (player == nil ? "Opening project…" : "Preparing playback…"))
            }
        }
        .fullScreenCover(isPresented:$showDesk) { DeskHome(desk:desk) { url in
            showDesk = false
            openFile(url)
        } }
        .task(id:phase) {
            guard phase == .active else { return }
            await desk.pollWhileActive()
        }
        .onOpenURL { url in receive(url) }
        .onChange(of: phase) { _, value in
            if value == .active { projects = ProjectLibrary() }
            if value == .background { DeskRefresh.schedule(desk) }
        }
        .alert("Delete local copy?", isPresented: Binding(
            get: { deleteProject != nil }, set: { if !$0 { deleteProject = nil } }
        ), presenting: deleteProject) { project in
            Button("Delete Local Copy", role: .destructive) { delete(project) }
            Button("Cancel", role: .cancel) {}
        } message: { project in
            Text("This permanently deletes “\(projects.label(for: project))” from this device, including its local media, timeline edits and notes. Back up any changes first. The original ZIP and feedback in Exports are kept.")
        }
        .safeAreaInset(edge: .top) {
            if let queued {
                HStack {
                    Text("Incoming review").font(.subheadline)
                    Spacer()
                    if let current = session {
                        Button("Open") {
                            if current.close() {
                                self.session = nil
                                cuts = Cut.recent()
                            }
                        }.disabled(!current.canTransfer)
                    } else if player != nil {
                        Text("Return to library to open").font(.caption)
                    } else {
                        Button("Open") {
                            self.queued = nil
                            present(queued)
                        }.disabled(loading)
                    }
                    Button("Dismiss") { self.queued = nil }
                }.padding(12).background(.regularMaterial)
            }
        }
        .onChange(of: session == nil && player == nil && !loading) { _, free in
            if free, let queued, package == nil {
                self.queued = nil
                present(queued)
            }
        }
        .alert(
            "Add package notes?",
            isPresented: Binding(
                get: { match != nil }, set: { if !$0 { match = nil } }
            ), presenting: match
        ) { match in
            Button("Keep Both") {
                if let package { finish(package, match) }
            }
            Button("View Package Only", role: .cancel) {}
        } message: { match in
            Text(
                "Add \(match.changes.pull.count) new or different notes to your \(match.local.notes.count) local notes? Both versions of conflicting edits will be kept."
            )
        }
        .fileImporter(
            isPresented: $importing,
            allowedContentTypes: pendingRepair == nil
                ? [.folder] : [.mpeg4Movie, .quickTimeMovie, UTType(filenameExtension: "m4v") ?? .movie]
        ) { result in
            do {
                let url = try result.get()
                if let cut = pendingRepair {
                    pendingRepair = nil
                    restore(cut, from: url)
                } else {
                    browse(url)
                }
            } catch {
                if (error as? CocoaError)?.code != .userCancelled { problem = error.localizedDescription }
            }
        }
        .sheet(item: $choices) { group in
            FolderBrowser(movies: group.movies, projects: group.projects) { file, paths, compare in
                choices = nil
                if let file, !file.lowercased().hasSuffix(".otio") {
                    open(group.directory.appendingPathComponent(file), directory: group.directory)
                } else {
                    openProject(group.directory, file: file, paths: paths, compare: compare)
                }
            }
        }
        .sheet(item: $fileRequest) { request in
            CloudFilePicker(request: request) { url in
                fileRequest = nil
                guard let url else { return }
                if case .library = request.action {
                    openFile(url)
                } else if let package {
                    findMovie(package, url: url)
                }
            }
        }
        .sheet(item: $rescue) { file in
            ShareSheet(url: file.url) { error in
                if let error { problem = error.localizedDescription + " The package is in fesReview → Exports." }
            }
        }
        .alert(
            "Restore offline video",
            isPresented: Binding(
                get: { repair != nil }, set: { if !$0 { repair = nil } }
            ), presenting: repair
        ) { cut in
            Button("Locate Original") { pick(repairing: cut) }
            Button("Export Notes") { export(cut) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text(OfflineVideoError().localizedDescription)
        }
        .alert("Couldn’t open review", isPresented: .constant(problem != nil)) {
            Button("OK") { problem = nil }
        } message: {
            Text(problem ?? "")
        }
        .confirmationDialog(
            "Remove the offline video?",
            isPresented: Binding(
                get: { remove != nil }, set: { if !$0 { remove = nil } }
            ), titleVisibility: .visible, presenting: remove
        ) { cut in
            Button("Remove offline video", role: .destructive) {
                do {
                    _ = try LocalReviews.workingFolder(cut.root)
                    try FileManager.default.removeItem(at: cut.root)
                    cuts = Cut.recent()
                } catch { problem = error.localizedDescription }
            }
        } message: { _ in
            Text(
                "Your notes stay in Files under fesReview → Reviews. Import the same video again to reconnect them."
            )
        }
        #if REVIEW_SMOKE && targetEnvironment(simulator)
            .task {
                if let step = ProcessInfo.processInfo.environment["REVIEW_IDEAS"] {
                    await IdeaChecks.run(step)
                    showDesk = true
                } else if let step = ProcessInfo.processInfo.environment["REVIEW_DESK_CHECK"] {
                    showDesk = true
                    await desk.checkDesk(step)
                } else if ProcessInfo.processInfo.environment["REVIEW_DESK_TAB"] != nil {
                    showDesk = true
                } else if let stage = ProcessInfo.processInfo.environment["REVIEW_LIBRARY_CHECK"] {
                    let docs = URL.documentsDirectory
                    do {
                        try await Task.detached { try ProjectLibrary.check(stage) }.value
                        projects = ProjectLibrary()
                        showArchived = stage == "prepare"
                        try "PASS".write(to: docs.appendingPathComponent(stage + ".txt"), atomically: true, encoding: .utf8)
                    } catch {
                        try? error.localizedDescription.write(to: docs.appendingPathComponent("failed.txt"), atomically: true, encoding: .utf8)
                    }
                } else if let item = ProcessInfo.processInfo.environment["REVIEW_PROJECT_INPUT"] {
                    let url = URL.documentsDirectory.appendingPathComponent(item)
                    if item.lowercased().hasSuffix(".zip") { openFile(url) } else { browse(url) }
                } else if ProcessInfo.processInfo.environment["REVIEW_RESUME"] != nil, let saved = cuts.first {
                    open(saved.video, existing: saved)
                } else if let timeline = ProcessInfo.processInfo.environment["REVIEW_OTIO"] {
                    openProject(.documentsDirectory, file: timeline, paths: [], compare: false)
                } else if let movie = ProcessInfo.processInfo.environment["REVIEW_SCREEN"] {
                    open(URL.documentsDirectory.appendingPathComponent(movie))
                } else if let filename = ProcessInfo.processInfo.environment["REVIEW_FIXTURE"] {
                    openFile(URL.documentsDirectory.appendingPathComponent((filename as NSString).lastPathComponent))
                }
            }
        #endif
    }

    private var openFileButton: some View {
        Button("Open File", systemImage: "doc") { fileRequest = FileRequest(.library) }
    }

    private var libraryActions: some View {
        HStack(spacing: 16) {
            Button("Open Folder", systemImage: "folder") { pick() }.frame(minHeight: 44)
            openFileButton.frame(minHeight: 44)
        }.font(.subheadline.weight(.semibold))
    }

    var library: some View {
        VStack(spacing: 0) {
            let title = (Text("fes").foregroundStyle(Color.accent) + Text("Review")).font(.title.bold())
            ViewThatFits(in: .horizontal) {
                HStack {
                    title
                    Spacer()
                    if !cuts.isEmpty || !projects.isEmpty { libraryActions }
                }
                VStack(alignment: .leading) {
                    title
                    if !cuts.isEmpty || !projects.isEmpty { libraryActions }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.padding(20)
            Button { showDesk = true } label: {
                HStack {
                    Image(systemName:"rectangle.stack.fill")
                    Text(desk.doc?.title ?? "Productions").font(.headline).lineLimit(1)
                    Spacer()
                    if desk.pending > 0 { Text("\(desk.pending) pending").font(.caption) }
                    Image(systemName:"chevron.right").font(.caption)
                }.padding(14).background(Color.panel,in:RoundedRectangle(cornerRadius:14))
            }.padding(.horizontal,18)
            if cuts.isEmpty && projects.isEmpty {
                Spacer()
                Image(systemName: "play.rectangle.on.rectangle.fill")
                    .font(.system(size: 64)).foregroundStyle(Color.accent).padding(.bottom, 20)
                Text("Start a review").font(.title2.bold())
                VStack(spacing: 8) {
                    Button("Open Folder", systemImage: "folder.fill") { pick() }
                        .buttonStyle(.borderedProminent).foregroundStyle(Color.ink)
                    Text("Compare takes or open an OTIO timeline")
                        .font(.subheadline).foregroundStyle(.secondary)
                    openFileButton.buttonStyle(.bordered).padding(.top, 12)
                    Text("Video, review package or project ZIP")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                .controlSize(.large).font(.headline).multilineTextAlignment(.center).padding()
                Spacer()
                Text("FESREV  ·  ZIP  ·  OTIO  ·  MP4  ·  MOV  ·  M4V").font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .padding()
            } else {
                List {
                    if !projects.active.isEmpty {
                        Section("Projects on this device") {
                            ForEach(projects.active) { project in
                                projectRow(project, archived: false)
                            }.listRowBackground(Color.panel)
                        }
                    }
                    if !projects.archived.isEmpty {
                        Section {
                            DisclosureGroup(isExpanded: $showArchived) {
                                ForEach(projects.archived) { project in
                                    projectRow(project, archived: true)
                                }
                            } label: {
                                Label("Archived projects (\(projects.archived.count))", systemImage: "archivebox")
                                    .font(.subheadline.weight(.medium)).frame(minHeight: 38)
                            }
                        } footer: {
                            if showArchived {
                                Text("Archived projects stay on this device. Opening one restores it to your list.")
                            }
                        }.listRowBackground(Color.panel)
                    }
                    if !cuts.isEmpty {
                        Section {
                            ForEach(cuts) { cut in
                                HStack {
                                    Button {
                                        open(cut.video, existing: cut)
                                    } label: {
                                        HStack(spacing: 14) {
                                            Image(systemName: "play.rectangle.fill").font(.title2)
                                            VStack(alignment: .leading, spacing: 6) {
                                                Text(cut.source.path).font(.headline).foregroundStyle(.white)
                                                    .lineLimit(2)
                                                Text(
                                                    "\(cut.count) \(cut.count == 1 ? "note" : "notes")   ·   \(ByteCountFormatter.string(fromByteCount: Int64(clamping: cut.source.size_bytes), countStyle: .file))"
                                                )
                                                .font(.subheadline).foregroundStyle(.secondary)
                                            }
                                            Spacer()
                                        }.padding(.vertical, 8)
                                    }
                                    .buttonStyle(.borderless)
                                    Menu {
                                        Button {
                                            export(cut)
                                        } label: {
                                            Label("Export Notes", systemImage: "square.and.arrow.up")
                                        }
                                        Button {
                                            pick(repairing: cut)
                                        } label: {
                                            Label("Locate Original", systemImage: "link")
                                        }
                                    } label: {
                                        Image(systemName: "ellipsis.circle").font(.title2).frame(width: 44, height: 44)
                                    }.accessibilityLabel("Review options")
                                }
                                .swipeActions {
                                    Button("Remove", role: .destructive) { remove = cut }
                                }
                            }.listRowBackground(Color.panel)
                        } header: {
                            Text("On this device")
                        } footer: {
                            Text(
                                "Working reviews are in Files → On My \(UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone") → fesReview → Reviews. Use Export Notes to back up a copy outside the app."
                            )
                        }
                    }
                }.scrollContentBackground(.hidden)
            }
        }.frame(maxWidth: 720)
    }

    private func projectRow(_ project: ProjectLibrary.Project, archived: Bool) -> some View {
        let title = projects.label(for: project)
        return HStack(spacing: 8) {
            Button { browse(project.folder) } label: {
                HStack(spacing: 12) {
                    Image(systemName: "film.stack").font(.title2)
                    Text(title).font(.headline).foregroundStyle(.white).multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                }.frame(minHeight: 44).contentShape(Rectangle())
            }.buttonStyle(.borderless)
            Menu {
                Button("Open Project", systemImage: "folder") { browse(project.folder) }
                projectActions(project, archived: archived)
            } label: {
                Image(systemName: "ellipsis.circle").font(.title2).frame(width: 44, height: 44)
            }.accessibilityLabel("Options for " + title)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            projectActions(project, archived: archived)
        }
    }

    @ViewBuilder private func projectActions(_ project: ProjectLibrary.Project, archived: Bool) -> some View {
        Button(archived ? "Restore" : "Archive", systemImage: archived ? "arrow.uturn.up" : "archivebox") {
            ProjectLibrary.setArchived(!archived, folder: project.folder)
            projects = ProjectLibrary()
            if projects.archived.isEmpty { showArchived = false }
        }.tint(Color.accent)
        if project.canDelete {
            Button("Delete Local Copy…", systemImage: "trash", role: .destructive) { deleteProject = project }
        }
    }

    private func delete(_ project: ProjectLibrary.Project) {
        guard !loading, !unpacking, !deletingProject, player == nil, session == nil, choices == nil else { return }
        deletingProject = true
        Task {
            defer {
                projects = ProjectLibrary()
                if projects.archived.isEmpty { showArchived = false }
                deletingProject = false
            }
            do {
                try await BackgroundTransfer.run("Delete local project") { try project.deleteLocalCopy() }
                ProjectLibrary.setArchived(false, folder: project.folder)
            } catch { problem = error.localizedDescription }
        }
    }

    // Files and the ideas inbox both supply copies, never a grant to the parent folder.
    private func openFile(_ url: URL) {
        switch url.pathExtension.lowercased() {
        case "mov", "mp4", "m4v": open(url, copiedMovie: true)
        case "otio": pick() // Resolve media beside the original timeline.
        case "fesrev", "zip": receive(url)
        default: problem = "Choose an MP4, MOV, M4V, review package or project ZIP."
        }
    }

    func receive(_ url: URL) {
        if ReviewAudioFiles.isLibraryImport(url) {
            guard showDesk || (session == nil && player == nil && !loading && !unpacking && package == nil) else {
                problem = "Return to the production library before importing review audio."
                return
            }
            showDesk = true
            Task { await desk.importReviewAudio(url) }
            return
        }
        if showDesk { showDesk = false }
        guard !unpacking && !deletingProject && queued == nil else {
            problem = "Another review is waiting. Finish opening it first."
            return
        }
        unpacking = true
        Task {
            defer { unpacking = false }
            do {
                let incoming = try await BackgroundTransfer.run("Open review package") { try IncomingDocument.read(url) }
                if session != nil || player != nil || loading || package != nil {
                    queued = incoming
                } else {
                    present(incoming)
                }
            } catch { problem = error.localizedDescription }
        }
    }

    func present(_ document: IncomingDocument) {
        switch document {
        case .project(let directory):
            projects = ProjectLibrary()
            browse(directory)
        case .review(let review):
            presentReview(review)
        }
    }

    func presentReview(_ incoming: ReviewPackage) {
        package = incoming
        cuts = Cut.recent()
        if let saved = cuts.first(where: {
            $0.source.sha256 == incoming.review.source.sha256
                && $0.source.size_bytes == incoming.review.source.size_bytes
        }) {
            findMovie(incoming, url: saved.video, existing: saved)
        }
    }

    func findMovie(_ incoming: ReviewPackage, url: URL, existing: Cut? = nil) {
        loading = true
        Task {
            let transfer = BackgroundTransfer.hold("Match review movie")
            defer { transfer.finish() }
            do {
                let candidate = try await incoming.match(url, existing: existing)
                if candidate.needsConfirmation {
                    loading = false
                    match = candidate
                } else {
                    finish(incoming, candidate)
                }
            } catch is OfflineVideoError {
                loading = false
            } catch {
                loading = false
                problem = error.localizedDescription
            }
        }
    }

    func finish(_ incoming: ReviewPackage, _ candidate: ReviewPackage.Match) {
        loading = true
        Task {
            defer { loading = false }
            do {
                let result = try await BackgroundTransfer.run("Import package notes") {
                    try incoming.merge(candidate)
                }
                let opened = Session(candidate.cut, result, candidate.times)
                opened.openedPackage(incoming.name)
                package = nil
                session = opened
            } catch { problem = error.localizedDescription }
        }
    }

    func export(_ cut: Cut) {
        loading = true
        Task {
            defer { loading = false }
            do {
                rescue = try await BackgroundTransfer.run("Export review notes") {
                    try cut.exportWithoutPlayback()
                }
            } catch {
                problem = error.localizedDescription
            }
        }
    }

    func restore(_ cut: Cut, from url: URL) {
        loading = true
        Task {
            do {
                try await BackgroundTransfer.run("Restore offline movie") { try cut.relink(url) }
                loading = false
                open(cut.video, existing: cut)
            } catch {
                loading = false
                problem = error.localizedDescription
            }
        }
    }

    func pick(repairing: Cut? = nil) {
        pendingRepair = repairing
        importing = true
    }

    func browse(_ directory: URL) {
        openingTimeline = true
        loading = true
        Task {
            let transfer = BackgroundTransfer.hold("Read project folder")
            defer { transfer.finish() }
            do {
                let (movies, projects) = try await Task.detached {
                    let movies = try VideoFolder.movies(in: directory)
                    let projects = try VideoFolder.scoped(directory) {
                        try FileManager.default.contentsOfDirectory(atPath: directory.path)
                            .filter { !$0.hasPrefix(".") && $0.lowercased().hasSuffix(".otio") }
                            .sorted { $0.localizedStandardCompare($1) == .orderedDescending }
                    }
                    if projects.count == 1 && !movies.isEmpty {
                        let casting = try? VideoFolder.scoped(directory) {
                            let file = try ProjectMedia.resolve(projects[0], in: directory)
                            return try coordinatedRead(file) { url in
                                guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                                    size < 32_000_000,
                                    let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? OTObject
                                else { return false }
                                return CastingRound.recognizes(root)
                            }
                        }
                        if casting == true { return ([], projects) as ([String], [String]) }
                    }
                    return (movies, projects)
                }.value
                loading = false
                guard !movies.isEmpty || !projects.isEmpty else {
                    throw ReviewError("Select the folder that contains the .otio file and Media together, or a folder containing a movie.")
                }
                if projects.count == 1 && movies.isEmpty {
                    openProject(directory, file: projects[0], paths: [], compare: false)
                } else {
                    openingTimeline = false
                    choices = Choices(directory: directory, movies: movies, projects: projects)
                }
            } catch {
                openingTimeline = false
                loading = false
                problem = error.localizedDescription
            }
        }
    }

    func openProject(_ directory: URL, file: String?, paths: [String], compare: Bool) {
        guard !loading else { return }
        openingTimeline = true
        loading = true
        let scoped = directory.startAccessingSecurityScopedResource()
        Task {
            let transfer = BackgroundTransfer.hold("Open project media")
            defer { transfer.finish() }
            defer {
                loading = false
                if player == nil { openingTimeline = false }
            }
            do {
                let timeline: EditTimeline
                if let file {
                    timeline = try await EditTimeline.read(file, in: directory)
                } else {
                    timeline = try await EditTimeline.make(directory, paths: paths, compare: compare)
                }
                ProjectLibrary.setArchived(false, folder: directory)
                let opened = TimelinePlayer(timeline)
                if compare { opened.mode = .compare }
                opened.dirty = file == nil
                projectAccess = scoped
                player = opened
                #if REVIEW_SMOKE && targetEnvironment(simulator)
                    if ProcessInfo.processInfo.environment["REVIEW_PROJECT_INPUT"] != nil {
                        Task {
                            if let round = timeline.casting { await opened.runCastingChecks(round) }
                            else { await opened.runArchiveChecks() }
                        }
                    } else if ProcessInfo.processInfo.environment["REVIEW_OTIO"] != nil
                        && ProcessInfo.processInfo.environment["REVIEW_SCREEN"] == nil
                    {
                        Task { await opened.runProjectChecks() }
                    }
                #endif
            } catch {
                if scoped { directory.stopAccessingSecurityScopedResource() }
                problem = error.localizedDescription
                #if REVIEW_SMOKE && targetEnvironment(simulator)
                    try? error.localizedDescription.write(
                        to: URL.documentsDirectory.appendingPathComponent("failed.txt"), atomically: true,
                        encoding: .utf8)
                #endif
            }
        }
    }

    func open(_ url: URL, existing: Cut? = nil, directory: URL? = nil, copiedMovie: Bool = false) {
        guard !loading else { return }
        loading = true
        Task {
            let transfer = BackgroundTransfer.hold("Open review movie")
            defer { transfer.finish() }
            let scoped = directory?.startAccessingSecurityScopedResource() == true
            defer {
                if scoped { directory?.stopAccessingSecurityScopedResource() }
                loading = false
            }
            do {
                let (cut, review, times) = try await Cut.open(url, existing: existing)
                let opened = Session(cut, review, times)
                session = opened
                #if REVIEW_SMOKE && targetEnvironment(simulator)
                    if ProcessInfo.processInfo.environment["REVIEW_SCREEN"] != nil { return }
                    if ProcessInfo.processInfo.environment["REVIEW_DRIVE_TEST"] != nil {
                        opened.transfer(destination: .drive)
                        return
                    }
                    if ProcessInfo.processInfo.environment["REVIEW_RESUME"] != nil {
                        let backup = try await BackgroundTransfer.run("Export review notes") {
                            try cut.exportWithoutPlayback()
                        }
                        try FileManager.default.copyItem(
                            at: backup.url, to: URL.documentsDirectory.appendingPathComponent("resumed.zip"))
                    }
                    if ProcessInfo.processInfo.environment["REVIEW_FIXTURE"] != nil {
                        await opened.runSmokeTest()
                        return
                    }
                #endif
                let chosen = directory.map { VideoFolder(directory: $0, movie: url.lastPathComponent) }
                opened.checkOnOpen(imported: existing == nil ? url : nil, chosen: chosen, copiedMovie: copiedMovie)
            } catch is OfflineVideoError {
                if let existing { repair = existing } else { problem = OfflineVideoError().localizedDescription }
            } catch { problem = error.localizedDescription }
        }
    }
}

struct MovieView: UIViewRepresentable {
    let player: AVPlayer
    final class Surface: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
    }
    func makeUIView(context: Context) -> Surface {
        let view = Surface()
        view.backgroundColor = .black
        (view.layer as? AVPlayerLayer)?.player = player
        return view
    }
    func updateUIView(_ view: Surface, context: Context) {
        if let layer = view.layer as? AVPlayerLayer, layer.player !== player { layer.player = player }
    }
    static func dismantleUIView(_ view: Surface, coordinator: ()) {
        (view.layer as? AVPlayerLayer)?.player = nil
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let url: URL
    let complete: (Error?) -> Void
    func makeUIViewController(context: Context) -> UIActivityViewController {
        let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        sheet.completionWithItemsHandler = { _, _, _, error in
            DispatchQueue.main.async { complete(error) }
        }
        return sheet
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

// Keep one delay across ZIP extraction, folder discovery, OTIO parsing and
// the first frame. SwiftUI cancels the task if opening finishes first.
private struct OpeningProgress: View {
    let stage: String
    @State private var visible = false

    var body: some View {
        ZStack {
            if visible {
                ProgressView(stage)
                    .controlSize(.large)
                    .tint(Color.accent)
                    .font(.subheadline.weight(.semibold))
                    .padding(24)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
            }
        }
        .allowsHitTesting(false)
        .task {
            do {
                try await Task.sleep(for: .milliseconds(300))
                try Task.checkCancellation()
                visible = true
            } catch {}
        }
    }
}
