import AVFoundation
import SwiftUI

struct ReviewView: View {
    @ObservedObject var session: Session
    var projectPlayer: TimelinePlayer? = nil
    var initialAction: NoteAction? = nil
    let close: () -> Void
    @State private var started = false
    @Environment(\.scenePhase) private var phase
    @Environment(\.verticalSizeClass) private var vertical
    enum FolderAction { case manualImport, link, save }
    @State private var folderAction: FolderAction = .link
    @State private var importing = false
    @State private var driveOptions = false
    @State private var showNotes = true
    @State private var frameEdit: FrameEdit?
    @State private var expanded = false
    @State private var screening = false
    @FocusState private var editing: UUID?

    var body: some View {
        GeometryReader { geometry in
            let wide =
                vertical == .compact || (geometry.size.width >= 700 && geometry.size.width > geometry.size.height)
            VStack(spacing: 0) {
                if !expanded && editing == nil { header }
                HStack(spacing: 0) {
                    VStack(spacing: 0) {
                        if editing == nil {
                            ZStack {
                                MovieView(player: session.player)
                                if !session.playing, let image = markedFrame {
                                    MarkedStill(url: session.cut.folder.appendingPathComponent(image)).id(image)
                                }
                            }
                            .frame(
                                maxWidth: .infinity,
                                maxHeight: showNotes && !wide && !expanded
                                    ? geometry.size.height * 0.36 : .infinity
                            )
                            .contentShape(Rectangle())
                            .onTapGesture { session.toggle() }
                            .overlay(alignment: .topLeading) {
                                markupButton(nil).background(.black.opacity(0.55), in: Circle()).padding(6)
                            }
                            .overlay(alignment: .topTrailing) {
                                HStack(spacing: 0) {
                                    ScreeningButton(start: screen).disabled(session.locked)
                                    Button {
                                        expanded.toggle()
                                        editing = nil
                                    } label: {
                                        Image(
                                            systemName: expanded
                                                ? "arrow.down.right.and.arrow.up.left"
                                                : "arrow.up.left.and.arrow.down.right"
                                        )
                                        .frame(width: 44, height: 44).background(
                                            .black.opacity(0.45), in: Circle())
                                    }.disabled(session.locked).foregroundStyle(.white).padding(6)
                                        .accessibilityLabel(
                                            expanded ? "Show review" : "Expand video")
                                }.padding(.trailing, 4)
                            }
                            transport
                            if !expanded { actions }
                        }
                    }.frame(maxWidth: editing == nil ? .infinity : 0, maxHeight: editing == nil ? .infinity : 0)
                    if wide && showNotes && !expanded {
                        notes.frame(width: editing == nil ? min(350, geometry.size.width * 0.38) : nil)
                    }
                }
                if !wide && showNotes && !expanded { notes }
            }
            .overlay {
                if let busy = session.busy {
                    ProgressView(busy).padding(24).background(
                        .regularMaterial, in: RoundedRectangle(cornerRadius: 18))
                }
            }
            .disabled(session.busy != nil)
        }
        .task {
            guard !started, let initialAction else { return }
            started = true
            switch initialAction {
            case .text:
                let id = session.addText()
                await Task.yield()
                editing = id
            case .voice: session.dictate()
            case .frame: session.screenshot(newNote: true)
            case .markup:
                do { frameEdit = try await session.prepareMarkup(newNote: true) }
                catch { session.problem = error.localizedDescription }
            }
        }
        .fullScreenCover(isPresented: $screening) {
            MovieScreening(session: session) {
                session.pause()
                screening = false
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.folder]) { result in
            switch result {
            case .success(let directory):
                if folderAction == .manualImport {
                    session.transfer(importing: directory)
                } else {
                    session.checkFolder(
                        VideoFolder(directory: directory, movie: session.movieName),
                        saving: folderAction == .save)
                }
            case .failure(let error):
                if (error as? CocoaError)?.code != .userCancelled { session.problem = error.localizedDescription }
            }
        }
        .fileDialogDefaultDirectory(session.suggestedFolder)
        .sheet(item: $session.fileRequest) { request in
            CloudFilePicker(request: request) { url in
                session.fileRequest = nil
                if case .export(let file) = request.action {
                    session.checkExport(file, at: url)
                } else if let url {
                    if case .copy = request.action {
                        session.checkZIP(ReviewZIP(url: url), importingCopy: true)
                    } else {
                        session.checkZIP(ReviewZIP(url: url))
                    }
                }
            }.interactiveDismissDisabled()
        }
        .confirmationDialog("Google Drive or Files", isPresented: $driveOptions, titleVisibility: .visible) {
            Button("Prepare Drive Upload") { session.transfer(destination: .drive) }
            Button("Link Package or ZIP…") { session.fileRequest = FileRequest(.link) }
            Button("Import Package or ZIP…") { session.fileRequest = FileRequest(.copy) }
            Button("Save Package As…") { session.transfer(destination: .files) }
            Button("Save ZIP As…") { session.transfer(destination: .filesZIP) }
            Button("Share ZIP…") { session.transfer(destination: .shareZIP) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                "For Google Drive, prepare a local package and upload it from the Drive app. You can also link or import an existing review ZIP."
            )
        }
        .alert(
            session.folderPrompt?.title ?? "Video folder",
            isPresented: Binding(
                get: { session.folderPrompt != nil },
                set: { if !$0 { session.folderPrompt = nil } }),
            presenting: session.folderPrompt
        ) { prompt in
            if let zip = prompt.zipConflict {
                Button("Keep Both") {
                    session.checkZIP(
                        zip, saving: prompt.saving, importingCopy: prompt.importingCopy, keepBoth: true)
                }
                Button("Cancel", role: .cancel) {}
            } else if let target = prompt.conflict {
                Button("Keep Both") { session.checkFolder(target, saving: prompt.saving, keepBoth: true) }
                Button("Cancel", role: .cancel) {}
            } else {
                Button("Choose Video Folder") { pickFolder(prompt.saving ? .save : .link) }
                Button("Google Drive or Files…") { driveOptions = true }
                Button("Work Locally", role: .cancel) { session.workLocally() }
            }
        } message: {
            Text($0.detail)
        }
        .overlay(alignment: .top) {
            if let notice = session.folderNotice {
                Text(notice).font(.subheadline.weight(.medium)).multilineTextAlignment(.center)
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                    .padding(.horizontal, 12).padding(.top, 50).allowsHitTesting(false)
                    .task(id: notice) {
                        try? await Task.sleep(for: .seconds(4))
                        if !Task.isCancelled { session.folderNotice = nil }
                    }
            }
        }
        #if REVIEW_SMOKE && targetEnvironment(simulator)
            .task {
                if ProcessInfo.processInfo.environment["REVIEW_SCREEN"] != nil {
                    try? await Task.sleep(for: .milliseconds(600))
                    screen()
                }
            }
            .onChange(of: session.review.notes.first?.markup) { _, marks in
                if marks != nil && ProcessInfo.processInfo.environment["REVIEW_PREVIEW"] != nil {
                    Task {
                        try? await Task.sleep(for: .seconds(2))
                        if frameEdit == nil { frameEdit = try? await session.prepareMarkup() }
                    }
                }
            }
        #endif
        .fullScreenCover(item: $frameEdit) { edit in
            MarkupEditor(session: session, edit: edit)
        }
        .sheet(item: $session.archive) { file in
            ShareSheet(url: file.url) { error in
                if let error {
                    session.problem = error.localizedDescription + " The export is in fesReview → Exports."
                } else {
                    session.folderNotice =
                        "Export kept in fesReview → Exports. Check the destination for upload status."
                }
            }
        }
        .alert(
            "Package ready on this device",
            isPresented: Binding(
                get: { session.driveUpload != nil }, set: { if !$0 { session.driveUpload = nil } }
            ), presenting: session.driveUpload
        ) { _ in
            Button("Done", role: .cancel) {}
        } message: { file in
            Text(
                "\(file.url.lastPathComponent)\n\(file.sizeLabel) · Verified locally\n\nIn the Google Drive app, open the destination folder, tap + → File upload and select this file under On My \(UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone") → fesReview → Exports. Tap Upload and check progress in Drive."
            )
        }
        .alert("fesReview", isPresented: .constant(session.problem != nil)) {
            Button("OK") { session.problem = nil }
        } message: {
            Text(session.problem ?? "")
        }
        .onChange(of: phase) { _, phase in session.background(phase == .background) }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) {
            notification in
            if notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                == AVAudioSession.InterruptionType.began.rawValue
            {
                session.pause()
                session.stopRecording(interrupted: true)
            }
        }
        .onReceive(
            NotificationCenter.default.publisher(
                for: AVPlayerItem.didPlayToEndTimeNotification, object: session.player.currentItem)
        ) { _ in
            if session.playing {
                session.pause()
                session.seek(session.times.count - 1)
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") { editing = nil }
            }
        }
    }

    func screen() {
        guard !session.locked else { return }
        editing = nil
        screening = true
        if !session.playing { session.toggle() }
    }

    var markedFrame: String? {
        guard let note = session.currentNote, note.markup != nil else { return nil }
        return note.screenshot
    }

    func markupButton(_ note: Note?) -> some View {
        Button {
            editing = nil
            Task {
                do {
                    frameEdit = try await session.prepareMarkup(for: note?.id)
                    showNotes = true
                } catch { session.problem = error.localizedDescription }
            }
        } label: {
            Image(systemName: note?.markup == nil ? "pencil.tip.crop.circle" : "pencil.tip.crop.circle.fill")
                .font(.title2).foregroundStyle(Color.accent).frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .accessibilityLabel(note?.markup == nil ? "Mark up frame" : "Edit frame markup")
        .disabled(session.savingImage || session.preparing || (note != nil && session.recording != nil))
    }

    func pickFolder(_ action: FolderAction) {
        session.pause()
        folderAction = action
        importing = true
    }

    var header: some View {
        HStack(spacing: 4) {
            Button {
                if session.close() { close() }
            } label: {
                Image(systemName: "chevron.left").frame(width: 44, height: 44)
            }.accessibilityLabel(session.cut.projectVideo == nil ? "Back to videos" : "Back to all notes").disabled(!session.canTransfer)
            VStack(alignment: .leading, spacing: 2) {
                Text(
                    session.takeTitle ?? (session.movieName.isEmpty ? session.cut.source.path : session.movieName)
                )
                .font(.subheadline.weight(.semibold))
                if session.cut.projectVideo != nil {
                    Label("Autosave · Back to all notes", systemImage: "checkmark.circle")
                        .font(.caption2).foregroundStyle(.secondary)
                } else if let zip = session.reviewZIP {
                    Label(zip.url.lastPathComponent, systemImage: "doc.zipper").font(.caption2).foregroundStyle(
                        .secondary)
                } else if let folder = session.location {
                    Label(folder.directory.lastPathComponent, systemImage: "folder")
                        .font(.caption2).foregroundStyle(.secondary)
                } else {
                    Text("On this device").font(.caption2).foregroundStyle(.secondary)
                }
            }
            .lineLimit(1).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
            if session.cut.projectVideo == nil {
                Button {
                    if let zip = session.reviewZIP {
                        session.checkZIP(zip, saving: true)
                    } else if let location = session.location {
                        session.checkFolder(location, saving: true)
                    } else {
                        session.folderPrompt = Session.FolderPrompt(
                            title: "Save review",
                            detail:
                                "Choose the video folder or save a review package to Files.",
                            saving: true)
                    }
                } label: {
                    Text("Save").font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(Color.accent.opacity(0.14), in: Capsule()).frame(minHeight: 44)
                }
                .accessibilityHint("Save the review to the linked folder or file").disabled(!session.canTransfer)
            }
            if let projectPlayer {
                FeedbackButton(p: projectPlayer, session: session).disabled(!session.canTransfer)
            } else {
                Button {
                    session.transfer()
                } label: {
                    Image(systemName: "square.and.arrow.up").frame(width: 44, height: 44)
                }.accessibilityLabel("Share fesReview package").disabled(!session.canTransfer)
            }
            Menu {
                Button("Screening", systemImage: "play.rectangle.fill", action: screen)
                Button(session.cut.projectVideo == nil ? "Save Review Package…" : "Save This Review Only…", systemImage: "doc.zipper") { session.transfer(destination: .files) }
                    .disabled(!session.canTransfer)
                if session.cut.projectVideo != nil {
                    Button("Share This Review Only as ZIP…", systemImage: "square.and.arrow.up") {
                        session.transfer(destination: .shareZIP)
                    }.disabled(!session.canTransfer)
                }
                if session.cut.projectVideo == nil {
                    Group {
                        Button("Google Drive or Files…", systemImage: "doc.zipper") { driveOptions = true }
                        Button(
                            session.reviewZIP == nil ? "Check Video Folder" : "Check Linked Review",
                            systemImage: "arrow.triangle.2.circlepath"
                        ) {
                            if let zip = session.reviewZIP {
                                session.checkZIP(zip)
                            } else if let location = session.location {
                                session.checkFolder(location, saving: false)
                            } else {
                                pickFolder(.link)
                            }
                        }
                        Button("Choose Video Folder…", systemImage: "folder") { pickFolder(.link) }
                        Button("Import Review Folder…", systemImage: "folder.badge.plus") {
                            pickFolder(.manualImport)
                        }
                    }.disabled(!session.canTransfer)
                    Divider()
                }
                Button("First frame", systemImage: "backward.end.fill") { session.seek(0) }
                Button("Last frame", systemImage: "forward.end.fill") { session.seek(session.times.count - 1) }
            } label: {
                Image(systemName: "ellipsis.circle").frame(width: 44, height: 44)
            }
            .disabled(session.locked)
        }.padding(.horizontal, 4)
    }

    var transport: some View {
        VStack(spacing: 0) {
            HStack {
                Text(timecode(session.anchor.time.seconds)).foregroundStyle(Color.accent)
                Spacer()
                Text("F \(String(session.frame))").foregroundStyle(.secondary)
                Spacer()
                Text(timecode(session.times.last!.seconds)).foregroundStyle(.secondary)
            }.font(.caption.monospacedDigit()).padding(.top, 8)
            Slider(
                value: Binding(get: { Double(session.frame) }, set: { session.seek(Int($0.rounded())) }),
                in: 0...Double(max(1, session.times.count - 1))
            )
            .accessibilityLabel("Video position").accessibilityValue(timecode(session.anchor.time.seconds))
            HStack(spacing: 0) {
                Button {
                    session.jump(-1)
                } label: {
                    Text("−1s").frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
                }
                step(-1)
                Button {
                    session.toggle()
                } label: {
                    Image(systemName: session.playing ? "pause.fill" : "play.fill")
                        .font(.title3).frame(width: 48, height: 48).foregroundStyle(Color.ink)
                        .background(Color.accent, in: Circle())
                }.accessibilityLabel(session.playing ? "Pause" : "Play").padding(.horizontal, 8)
                step(1)
                Button {
                    session.jump(1)
                } label: {
                    Text("+1s").frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
                }
            }.font(.body.weight(.semibold)).foregroundStyle(.white)
        }.padding(.horizontal, 16).padding(.bottom, 8).disabled(session.locked)
    }

    func step(_ delta: Int) -> some View {
        Button {
            session.pause()
            session.seek(session.frame + delta)
        } label: {
            Image(systemName: delta < 0 ? "backward.frame.fill" : "forward.frame.fill")
                .frame(maxWidth: .infinity, minHeight: 44)
        }.accessibilityLabel(delta < 0 ? "Previous frame" : "Next frame")
    }

    var actions: some View {
        HStack(spacing: 8) {
            Button {
                editing = nil
                showNotes = true
                session.dictate()
            } label: {
                HStack(spacing: 6) {
                    if session.preparing {
                        ProgressView()
                    } else {
                        Image(systemName: session.recording == nil ? "mic.fill" : "stop.fill")
                    }
                    if session.recording != nil { Text("Stop") } else { Text("Dictate") }
                }
                .frame(maxWidth: .infinity, minHeight: 46)
                .background(session.recording == nil ? Color.accent : Color.red, in: Capsule())
                .foregroundStyle(session.recording == nil ? Color.ink : Color.white)
            }.disabled(session.preparing)
            Button {
                showNotes = true
                session.screenshot()
            } label: {
                if session.savingImage {
                    ProgressView().frame(width: 46, height: 46)
                } else {
                    Image(systemName: "camera.fill").frame(width: 46, height: 46)
                }
            }.accessibilityLabel("Save frame").disabled(session.savingImage || session.preparing)
            Button {
                showNotes = true
                let id = session.addText()
                Task { @MainActor in editing = id }
            } label: {
                Image(systemName: "square.and.pencil").frame(width: 46, height: 46)
            }.accessibilityLabel("Type note").disabled(session.locked)
            Button {
                editing = nil
                showNotes.toggle()
            } label: {
                Image(systemName: showNotes ? "text.bubble.fill" : "text.bubble").frame(width: 46, height: 46)
            }.accessibilityLabel(showNotes ? "Hide notes" : "Show notes")
        }.font(.body.weight(.semibold)).padding(.horizontal, 12).padding(.bottom, 8)
    }

    var notes: some View {
        VStack(spacing: 0) {
            Divider()
            HStack {
                Text("Notes").font(.headline)
                Text("\(session.review.notes.count)").foregroundStyle(.secondary)
                Spacer()
                if let last = session.lastDeleted, editing == nil, session.recording == nil {
                    Button {
                        session.undoDelete()
                    } label: {
                        Label("Undo", systemImage: "arrow.uturn.backward")
                            .font(.subheadline.weight(.semibold)).frame(minHeight: 44)
                    }
                    .disabled(!session.canDelete)
                    .accessibilityLabel("Undo deletion at " + timecode(last.anchor.time.seconds))
                }
                if editing != nil {
                    Button("Done") { editing = nil }
                } else if session.recording != nil {
                    Label("Recording", systemImage: "circle.fill").foregroundStyle(.red)
                } else if session.downloading {
                    Text("Downloading speech model…").font(.caption)
                }
            }.padding(.horizontal, 16).frame(height: 44)
            if session.review.notes.isEmpty {
                Text("Dictate, capture a frame, or type a note.")
                    .font(.subheadline).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).padding().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { scroll in
                    List(session.review.notes.reversed()) { note in
                        noteRow(note)
                            .buttonStyle(.borderless)
                            .listRowInsets(EdgeInsets(top: 0, leading: 12, bottom: 10, trailing: 12))
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color.clear)
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                if session.canDelete {
                                    Button("Delete", systemImage: "trash", role: .destructive) {
                                        deleteNote(note.id)
                                    }
                                }
                            }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .scrollDismissesKeyboard(.interactively)
                    .onAppear {
                        if session.cut.projectVideo != nil, let current = session.currentNote {
                            scroll.scrollTo(current.id, anchor: .top)
                        }
                    }
                    .onChange(of: session.review.notes.map(\.id)) { previous, current in
                        guard current.count > previous.count else { return }
                        let known = Set(previous)
                        if let added = current.last(where: { !known.contains($0) }) {
                            scroll.scrollTo(added, anchor: .top)
                        }
                    }
                }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity).background(Color.ink)
    }

    func deleteNote(_ id: UUID) {
        editing = nil
        session.deleteNote(id)
    }

    func noteRow(_ note: Note) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 0) {
                Button {
                    editing = nil
                    session.seek(note.anchor.frame_index, noteID: note.id)
                } label: {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(timecode(note.anchor.time.seconds))
                            .font(.subheadline.monospacedDigit().weight(.semibold))
                        Text("F \(String(note.anchor.frame_index))").font(.caption).foregroundStyle(.secondary)
                    }
                    .lineLimit(1).minimumScaleFactor(0.7).frame(minHeight: 48)
                }.disabled(session.locked)
                Spacer(minLength: 4)
                if note.screenshot != nil && note.markup == nil {
                    Image(systemName: "photo.fill").accessibilityLabel("Still attached")
                }
                markupButton(note)
                if !note.audio.isEmpty {
                    Button {
                        session.listen(note)
                    } label: {
                        Image(systemName: "waveform").frame(width: 44, height: 40)
                    }
                    .disabled(session.locked).accessibilityLabel("Play or stop voice note")
                }
                Menu {
                    Button("Delete Note", systemImage: "trash", role: .destructive) {
                        deleteNote(note.id)
                    }
                } label: {
                    Image(systemName: "ellipsis.circle").font(.title3).frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .disabled(!session.canDelete)
                .accessibilityLabel("Note options at " + timecode(note.anchor.time.seconds))
            }
            if let marks = note.markup {
                let labels = marks.filter { $0.kind == .text }.map(\.text)
                if !labels.isEmpty {
                    Label(labels.joined(separator: " · "), systemImage: "textformat")
                        .font(.footnote).foregroundStyle(Color.accent)
                }
            }
            TextField(
                "Add a note…",
                text: Binding(
                    get: { note.transcript },
                    set: { text in
                        session.change(note.id) {
                            $0.transcript = text
                            $0.edited = true
                        }
                    }), axis: .vertical
            )
            .focused($editing, equals: note.id).lineLimit(1...12).disabled(
                session.recording != nil || session.preparing
            )
            .onChange(of: editing) { _, id in if id == note.id { session.pause() } }
            if note.state == .transcribing { ProgressView("Transcribing…").font(.caption) }
            if let error = note.error {
                Text(error).font(.caption).foregroundStyle(.secondary)
                if !note.audio.isEmpty {
                    Button("Retry transcription") { session.transcribe(note.id) }.disabled(session.locked)
                }
            }
        }
        .padding(.horizontal, 14).padding(.bottom, 14).background(
            Color.panel, in: RoundedRectangle(cornerRadius: 14))
    }
}

struct MarkedStill: View {
    let url: URL
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image { Image(uiImage: image).resizable().scaledToFit() } else { Color.clear }
        }
        .task(id: url) {
            let path = url.path
            image = await Task.detached { UIImage(contentsOfFile: path) }.value
        }
    }
}
