import AVFoundation
import SwiftUI

// Transparent layer over the aspect-fitted image. The gesture never covers the letterbox.
private struct MarkLayer: UIViewRepresentable {
    var marks: [Mark]
    var selected: UUID?
    final class Drawing: UIView {
        var marks = [Mark]()
        var selected: UUID?
        override func draw(_ rect: CGRect) {
            MarkGeometry.draw(marks, in: bounds.size, selected: selected)
        }
    }
    func makeUIView(context: Context) -> Drawing {
        let view = Drawing()
        view.isOpaque = false
        view.backgroundColor = .clear
        view.contentMode = .redraw
        view.isUserInteractionEnabled = false
        return view
    }
    func updateUIView(_ view: Drawing, context: Context) {
        view.marks = marks
        view.selected = selected
        view.setNeedsDisplay()
    }
}

struct MarkupEditor: View {
    @ObservedObject var session: Session
    let edit: FrameEdit
    var body: some View {
        ImageMarkup(edit:edit, recording:session.recording != nil, stop:{ session.stopRecording() }) { marks in
            try await session.saveMarkup(edit,marks:marks)
        }
    }
}

struct ImageMarkup: View {
    let edit: FrameEdit
    let recording: Bool
    let stop: () -> Void
    let commit: ([Mark]) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var draft: MarkupDraft
    @State private var tool: Mark.Kind?
    @State private var temporary: Mark?
    @State private var moving: Mark?
    @State private var started = false
    @State private var writing = false
    @FocusState private var typing: Bool
    @State private var saving = false
    @State private var confirmDiscard = false
    @State private var error: String?

    init(edit:FrameEdit, recording:Bool = false, stop:@escaping ()->Void = {},
         commit:@escaping ([Mark]) async throws -> Void) {
        self.recording = recording
        self.stop = stop
        self.commit = commit
        self.edit = edit
        _draft = State(initialValue: MarkupDraft(edit.note.markup ?? []))
        _tool = State(initialValue: edit.note.markup == nil ? .oval : nil)
    }

    var changed: Bool { draft.marks != (edit.note.markup ?? []) }
    var hint: String {
        switch tool {
        case .oval: return "Drag around a detail to circle it"
        case .arrow: return "Drag toward the detail"
        case .pen: return "Draw on the frame"
        case .text: return "Tap the frame to place text"
        case nil:
            return draft.selection == nil ? "Select a mark or drag it to move" : "Drag to move the selected mark"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if !writing {
                header
            } else if recording {
                Button {
                    stop()
                } label: {
                    Label("Stop recording", systemImage: "stop.circle.fill").foregroundStyle(.red).frame(
                        minHeight: 44)
                }
            }
            GeometryReader { area in
                let rect = AVMakeRect(
                    aspectRatio: edit.image.size, insideRect: CGRect(origin: .zero, size: area.size))
                ZStack {
                    Image(uiImage: edit.image).resizable()
                    MarkLayer(marks: draft.preview(temporary), selected: temporary == nil ? draft.selection : nil)
                }
                .frame(width: rect.width, height: rect.height)
                .clipped().contentShape(Rectangle())
                .gesture(gesture(in: rect.size), including: writing ? .none : .all)
                .position(x: rect.midX, y: rect.midY)
            }.background(.black)
            if writing {
                textBar
            } else {
                controls
            }
        }
        .background(Color.ink.ignoresSafeArea())
        .foregroundStyle(.white)
        .disabled(saving)
        .interactiveDismissDisabled()
        .confirmationDialog("Discard your changes?", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("Discard changes", role: .destructive) { dismiss() }
        }
        .alert("Couldn’t save markup", isPresented: .constant(error != nil)) {
            Button("OK") { error = nil }
        } message: {
            Text(error ?? "")
        }
    }

    var header: some View {
        HStack(spacing: 4) {
            Button("Cancel") {
                if changed { confirmDiscard = true } else { dismiss() }
            }.frame(minHeight: 44)
            Spacer()
            if recording {
                Button {
                    stop()
                } label: {
                    Label("Stop", systemImage: "stop.circle.fill").foregroundStyle(.red)
                }
            } else {
                ViewThatFits {
                    Text(timecode(edit.note.anchor.time.seconds)).monospacedDigit()
                    Text("F \(edit.note.anchor.frame_index)")
                    EmptyView()
                }.font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer()
            icon("arrow.uturn.backward", "Undo") { draft.undo() }.disabled(!draft.canUndo).opacity(
                draft.canUndo ? 1 : 0.35)
            icon("arrow.uturn.forward", "Redo") { draft.redo() }.disabled(!draft.canRedo).opacity(
                draft.canRedo ? 1 : 0.35)
            Button {
                saving = true
                Task {
                    defer { saving = false }
                    do {
                        try await commit(draft.marks)
                        dismiss()
                    } catch { self.error = error.localizedDescription }
                }
            } label: {
                if saving { ProgressView() } else { Text("Done").fontWeight(.semibold).foregroundStyle(Color.accent) }
            }.frame(minWidth: 50, minHeight: 44)
        }.padding(.horizontal, 12)
    }

    var controls: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                Text(hint).font(.footnote).foregroundStyle(.white.opacity(0.78)).lineLimit(1).minimumScaleFactor(0.75)
                if let selected = draft.selected, selected.kind == .text {
                    Button("Edit text") { startText(selected) }
                        .font(.subheadline.bold()).foregroundStyle(Color.accent).frame(minHeight: 40)
                }
            }.frame(minHeight: 34)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 16) {
                    tools
                    Divider().frame(height: 30)
                    palette
                }
                VStack(spacing: 0) {
                    tools
                    palette
                }
            }
        }.padding(.bottom, 4)
    }

    var tools: some View {
        HStack(spacing: 0) {
            toolButton(nil, "cursorarrow", "Select and move")
            toolButton(.oval, "circle", "Circle")
            toolButton(.arrow, "arrow.up.right", "Arrow")
            toolButton(.pen, "pencil.tip", "Freehand pen")
            toolButton(.text, "textformat", "Text")
            Menu {
                ForEach(MarkSize.allCases, id: \.self) { size in
                    Button {
                        draft.size = size
                        if var selected = draft.selected {
                            selected.size = size
                            draft.commit(selected)
                        }
                    } label: {
                        if size == draft.size {
                            Label(size.rawValue.capitalized, systemImage: "checkmark")
                        } else {
                            Text(size.rawValue.capitalized)
                        }
                    }
                }
            } label: {
                Image(systemName: "lineweight").frame(width: 44, height: 44)
            }.accessibilityLabel("Stroke and text size")
            icon("trash", "Delete selected mark") { draft.delete() }
                .foregroundStyle(.red).disabled(draft.selection == nil).opacity(draft.selection == nil ? 0.35 : 1)
        }.fixedSize()
    }

    var palette: some View {
        HStack(spacing: 0) {
            ForEach(Ink.allCases, id: \.self) { ink in
                Button {
                    draft.ink = ink
                    if var selected = draft.selected {
                        selected.ink = ink
                        draft.commit(selected)
                    }
                } label: {
                    Circle().fill(Color(uiColor: ink.color))
                        .overlay(Circle().stroke(.white.opacity(0.4), lineWidth: 1))
                        .frame(width: 25, height: 25)
                        .overlay {
                            if draft.ink == ink {
                                Image(systemName: "checkmark").font(.caption.bold())
                                    .foregroundStyle(Color(uiColor: ink.contrast))
                            }
                        }.frame(width: 44, height: 44).contentShape(Rectangle())
                }.accessibilityLabel(ink.rawValue.capitalized)
                    .accessibilityAddTraits(draft.ink == ink ? .isSelected : [])
            }
        }.fixedSize()
    }

    func icon(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).frame(width: 44, height: 44).contentShape(Rectangle()) }
            .accessibilityLabel(label)
            .hoverEffect(.highlight)
    }

    func toolButton(_ kind: Mark.Kind?, _ symbol: String, _ label: String) -> some View {
        icon(symbol, label) {
            tool = kind
            draft.selection = nil
            resetDrag()
        }
        .foregroundStyle(tool == kind ? Color.ink : Color.white)
        .background(tool == kind ? Color.accent : .clear, in: RoundedRectangle(cornerRadius: 12))
        .accessibilityAddTraits(tool == kind ? .isSelected : [])
    }

    func gesture(in size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { drag in
                let start = size.normalized(drag.startLocation)
                if !started {
                    started = true
                    if let tool {
                        draft.selection = nil
                        temporary = Mark(kind: tool, ink: draft.ink, size: draft.size, points: [start])
                    } else {
                        moving = draft.hit(start, in: size)
                        draft.select(moving)
                    }
                }
                let point = size.normalized(drag.location)
                switch tool {
                case .oval, .arrow: temporary?.points = [start, point]
                case .pen:
                    if let previous = temporary?.points.last,
                        hypot(point.x - previous.x, point.y - previous.y) > 0.001
                    {
                        temporary?.points.append(point)
                    }
                case .text: break
                case nil:
                    temporary = moving?.moved(by: CGSize(width: point.x - start.x, height: point.y - start.y))
                }
            }
            .onEnded { drag in
                guard let mark = temporary else {
                    resetDrag()
                    return
                }
                if tool == .text {
                    startText(mark)
                    return
                }
                if tool == nil
                    || (mark.points.count > 1 && hypot(drag.translation.width, drag.translation.height) > 3)
                    || (tool == .pen && mark.points.count > 3)
                {
                    if tool != .oval || (abs(drag.translation.width) > 3 && abs(drag.translation.height) > 3) {
                        draft.commit(mark)
                        if tool != .pen { tool = nil }
                    }
                }
                resetDrag()
            }
    }

    func resetDrag() {
        started = false
        temporary = nil
        moving = nil
    }

    func startText(_ mark: Mark) {
        resetDrag()
        temporary = mark
        writing = true
    }

    var textBar: some View {
        HStack {
            Button("Cancel") {
                writing = false
                resetDrag()
            }
            TextField(
                "Type on this frame",
                text: Binding(
                    get: { temporary?.text ?? "" },
                    set: { temporary?.text = String($0.prefix(200)) }
                ), axis: .vertical
            ).lineLimit(1...4).textFieldStyle(.roundedBorder).focused($typing).onAppear { typing = true }
            Button("Apply") {
                guard var mark = temporary else { return }
                mark.text = mark.text.trimmingCharacters(in: .whitespacesAndNewlines)
                draft.commit(mark)
                writing = false
                tool = nil
                resetDrag()
            }.foregroundStyle(Color.accent).fontWeight(.semibold)
                .disabled(temporary?.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        }.padding(12)
    }
}
