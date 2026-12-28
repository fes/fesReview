import AVFoundation
import SwiftUI

extension TimelinePlayer {
    func takeLabel(_ i: Int, _ n: Int) -> String {
        let clip = project.shots[i]
        if project.casting != nil { return clip.takes[n].label }
        let description = blind ? "Take \(n + 1)" : clip.takes[n].label
        guard i == index && clip.takes.count > 1 else { return description }
        if n == left { return "A · " + description }
        if n == right { return "B · " + description }
        return description
    }
}

struct CastingTarget: Identifiable {
    let shot: Int
    let take: Int
    let seconds: Double
    var id: String { "\(shot)-\(take)" }
}

struct ProjectNotesView: View {
    var castingTarget: CastingTarget?
    private func matches(_ row: ProjectNote) -> Bool {
        if let t = castingTarget { return row.shot == t.shot && row.take == t.take && !row.all }
        return row.shot == p.index
    }
    @ObservedObject var p: TimelinePlayer
    @Environment(\.dismiss) private var dismiss
    @State private var notes = [ProjectNote]()
    @State private var loading = true
    @State private var currentOnly = false
    @State private var scope = -1
    @State private var action: NoteAction?
    @State private var error: String?
    @State private var query = ""
    @State private var refresh = 0

    private var shown: [ProjectNote] {
        notes.filter { row in
            if currentOnly && !matches(row) { return false }
            let text = row.note.transcript + " " + shotTitle(row.shot) + " " + scopeTitle(row)
            return query.isEmpty || text.localizedCaseInsensitiveContains(query)
        }
    }

    func shotTitle(_ i: Int) -> String {
        p.blind ? "Shot \(i+1)" : "\(i+1) · " + p.project.shots[i].name
    }
    func scopeTitle(_ row: ProjectNote) -> String {
        row.all ? "All takes" : p.takeLabel(row.shot, row.take)
    }
    var body: some View {
        NavigationStack {
            List {
                Section {
                    composer
                }.listRowBackground(Color.panel)
                Section {
                    Picker("Show notes", selection: $currentOnly) {
                        Text("Whole project (\(notes.count))").tag(false)
                        Text((castingTarget == nil ? "This shot" : "This candidate") + " (\(notes.filter(matches).count))").tag(true)
                    }.pickerStyle(.segmented)
                    if loading { ProgressView() }
                    else if shown.isEmpty { Text("No notes here yet.").foregroundStyle(.secondary) }
                    ForEach(shown) { row in
                        Button {
                            action = nil
                            p.reviewTake(row.take, at: row.shot, all: row.all, noteID: row.note.id)
                        } label: { entry(row) }
                    }
                }.listRowBackground(Color.panel)
            }
            .scrollContentBackground(.hidden).background(Color.ink)
            .searchable(text: $query, prompt: "Find a note, shot or take")
            .navigationTitle("Notes").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .primaryAction) { FeedbackButton(p: p) }
            }
            .disabled(p.working)
            .overlay {
                if p.working {
                    ProgressView("Opening note…").padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
            }
        }
        .task(id: refresh) {
            loading = true
            do {
                let project = p.project
                notes = try await BackgroundTransfer.run("Read project feedback") { try project.feedback() }
            } catch { self.error = error.localizedDescription }
            loading = false
        }
        .alert("Notes", isPresented: .constant(error != nil || p.problem != nil)) {
            Button("OK") { error = nil; p.problem = nil }
        } message: { Text(error ?? p.problem ?? "") }
        .fullScreenCover(isPresented: Binding(get: { p.session != nil }, set: { if !$0 { p.session = nil } }),
                         onDismiss: { refresh += 1 }) {
            if let session = p.session {
                ReviewView(session: session, projectPlayer: p, initialAction: action) { p.session = nil }
                    .interactiveDismissDisabled()
            }
        }
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let target = castingTarget {
                Text("New note · " + p.takeLabel(target.shot, target.take) + " · " + timecode(target.seconds))
                    .font(.headline).foregroundStyle(Color.accent)
            } else {
                Text(shotTitle(p.index)).font(.headline).lineLimit(2)
                Text("New note at " + timecode(Double(p.startFrame + p.relative) / p.project.rate))
                    .font(.subheadline.monospacedDigit()).foregroundStyle(Color.accent)
                if p.shot.takes.count > 1 {
                    Picker("Applies to", selection: $scope) {
                        Text("All").tag(-1)
                        Text("A").tag(p.left)
                        Text("B").tag(p.right)
                    }.pickerStyle(.segmented)
                    if p.shot.takes.count > 2 {
                        Menu("Other takes…") {
                            ForEach(p.shot.takes.indices, id: \.self) { n in
                                Button(p.takeLabel(p.index, n)) { scope = n }
                            }
                        }
                    }
                    Text(scope == -1 ? "All takes of this shot · frame from " + p.takeLabel(p.index, p.selectedTake)
                         : p.takeLabel(p.index, scope)).font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 8) {
                ForEach(NoteAction.allCases, id: \.self) { kind in
                    Button {
                        action = kind
                        if let t = castingTarget {
                            p.reviewTake(t.take, at: t.shot, seconds: t.seconds)
                        } else {
                            let all = scope == -1 && p.shot.takes.count > 1
                            p.reviewTake(scope < 0 ? p.selectedTake : scope, all: all)
                        }
                    } label: {
                        VStack(spacing: 4) {
                            Image(systemName: kind.icon)
                            Text(kind.rawValue).font(.caption.weight(.semibold))
                        }
                        .frame(maxWidth: .infinity, minHeight: 52)
                        .background(Color.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                    }.buttonStyle(.borderless)
                }
            }
        }.padding(.vertical, 5)
    }

    private func entry(_ row: ProjectNote) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(row.timelineTime.map(timecode) ?? "Outside trim").font(.caption.monospacedDigit().bold())
                Spacer()
                if !row.note.audio.isEmpty { Image(systemName: "waveform") }
                if row.note.screenshot != nil { Image(systemName: row.note.markup == nil ? "photo" : "pencil.tip.crop.circle") }
                Image(systemName: "chevron.right").font(.caption2)
            }.foregroundStyle(Color.accent)
            Text(shotTitle(row.shot)).font(.subheadline.bold()).foregroundStyle(.white)
            Text(scopeTitle(row)).font(.caption.weight(.semibold)).foregroundStyle(.orange)
            if !row.note.transcript.isEmpty {
                Text(row.note.transcript).font(.subheadline).foregroundStyle(.white.opacity(0.88)).lineLimit(4)
            }
        }.padding(.vertical, 5).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
    }
}

enum NoteAction: String, CaseIterable {
    case text = "Type", voice = "Dictate", frame = "Still", markup = "Mark up"
    var icon: String {
        switch self {
        case .text: "square.and.pencil"
        case .voice: "mic.fill"
        case .frame: "camera.fill"
        case .markup: "pencil.tip.crop.circle"
        }
    }
}

struct FeedbackButton: View {
    @ObservedObject var p: TimelinePlayer
    var session: Session? = nil
    var beforeOpen: (() -> Void)?
    @State private var showing = false
    var body: some View {
        Button {
            guard session?.prepareFeedback() != false else { return }
            p.pause()
            beforeOpen?()
            showing = true
        } label: {
            Image(systemName: "square.and.arrow.up").frame(width: 40, height: 44)
        }.accessibilityLabel("Export project feedback")
        .sheet(isPresented: $showing) { FeedbackSheet(p: p) }
    }
}

private struct FeedbackSheet: View {
    @ObservedObject var p: TimelinePlayer
    @Environment(\.dismiss) private var dismiss
    @State private var busy = false
    @State private var file: SharedArchive?
    @State private var sharing = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List {
                Section("Working project") {
                    Label(p.project.locationPath, systemImage: "folder").textSelection(.enabled)
                    if let file = p.project.fileName { Text(file).font(.caption) }
                    Text(p.project.casting != nil ? "Your ballot and notes autosave here. The original ZIP stays unchanged." : "Notes autosave here beside the timeline. Save updates the timeline in this folder. The imported ZIP stays unchanged.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("Feedback only") {
                    Text(p.project.casting != nil ? "Send your casting ballot, reasons, notes, recordings and marked frames. The audition media stays out of the ZIP." : "Include every shot’s notes, recordings, frames, markup, ratings and take choices. Movies and source media stay out of this ZIP.")
                    if p.dirty {
                        Text("This snapshot includes unsaved take choices. Use Save to keep your timeline edits.").font(.footnote)
                    }
                    if let file {
                        Label(file.url.lastPathComponent, systemImage: "checkmark.circle.fill").foregroundStyle(Color.accent)
                        Text("\(file.sizeLabel) · Files → On My \(UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone") → fesReview → Exports")
                            .font(.subheadline)
                        Button("Share Feedback ZIP…", systemImage: "square.and.arrow.up") { sharing = true }
                        Text("You can upload this file from Drive when you’re online. Check Drive for upload completion.")
                            .font(.footnote).foregroundStyle(.secondary)
                    } else if busy {
                        ProgressView("Preparing and verifying feedback…")
                    } else {
                        Button("Export Feedback ZIP", systemImage: "doc.zipper") {
                            busy = true
                            let snapshot = p.project
                            Task {
                                defer { busy = false }
                                do {
                                    file = try await BackgroundTransfer.run("Export project feedback") {
                                        try snapshot.exportFeedback()
                                    }
                                } catch { self.error = error.localizedDescription }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Project & feedback").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() }.disabled(busy) }
        }
        .interactiveDismissDisabled(busy)
        .sheet(isPresented: $sharing) {
            if let file { ShareSheet(url: file.url) { if let failure = $0 { error = failure.localizedDescription } } }
        }
        .alert("Feedback", isPresented: .constant(error != nil)) {
            Button("OK") { error = nil }
        } message: { Text(error ?? "") }
    }
}
