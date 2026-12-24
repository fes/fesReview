import UIKit

enum Ink: String, Codable, CaseIterable {
    case yellow, red, mint, cyan, pink, white, black

    var color: UIColor {
        switch self {
        case .yellow: return UIColor(red: 1, green: 0.87, blue: 0.12, alpha: 1)
        case .red: return UIColor(red: 1, green: 0.25, blue: 0.22, alpha: 1)
        case .mint: return UIColor(red: 0.32, green: 1, blue: 0.54, alpha: 1)
        case .cyan: return UIColor(red: 0.12, green: 0.86, blue: 1, alpha: 1)
        case .pink: return UIColor(red: 1, green: 0.41, blue: 0.84, alpha: 1)
        case .white: return .white
        case .black: return .black
        }
    }
    var contrast: UIColor { self == .black ? .white : .black }
}

enum MarkSize: String, Codable, CaseIterable {
    case small, medium, large
    var factor: CGFloat {
        switch self {
        case .small: return 0.72
        case .medium: return 1
        case .large: return 1.45
        }
    }
}

struct Mark: Identifiable, Equatable, Codable {
    enum Kind: String, Codable { case oval, arrow, pen, text }
    var id = UUID()
    var kind: Kind
    var ink: Ink
    var size: MarkSize
    // Coordinates are fractions of the oriented frame, never of the screen or letterbox.
    var points: [CGPoint]
    var text = ""

    static func validate(_ marks: [Mark]) throws {
        guard !marks.isEmpty, marks.count <= 500, Set(marks.map(\.id)).count == marks.count,
            marks.reduce(0, { $0 + $1.points.count }) <= 100_000,
            marks.allSatisfy({ m in
                m.text.count <= 200 && m.points.allSatisfy { (0...1).contains($0.x) && (0...1).contains($0.y) }
                    && (m.kind == .text
                        ? m.points.count == 1 && !m.text.isEmpty
                        : m.kind == .pen ? m.points.count >= 2 : m.points.count == 2)
            })
        else { throw ReviewError("Invalid or unusually large frame markup.") }
    }

    func moved(by delta: CGSize) -> Mark {
        var copy = self
        let xs = points.map(\.x)
        let ys = points.map(\.y)
        let dx = min(1 - (xs.max() ?? 1), max(-(xs.min() ?? 0), delta.width))
        let dy = min(1 - (ys.max() ?? 1), max(-(ys.min() ?? 0), delta.height))
        copy.points = points.map { CGPoint(x: $0.x + dx, y: $0.y + dy) }
        return copy
    }

    func geometry(_ canvas: CGSize) -> MarkGeometry {
        MarkGeometry(self, canvas: canvas)
    }
}

extension CGSize {
    var drawingSpace: CGSize {
        let scale = 600 / max(1, min(width, height))
        return CGSize(width: width * scale, height: height * scale)
    }
    func normalized(_ p: CGPoint) -> CGPoint {
        CGPoint(x: min(1, max(0, p.x / max(width, 1))), y: min(1, max(0, p.y / max(height, 1))))
    }
    func location(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x * width, y: p.y * height) }
}

// Both the editor and the full-resolution PNG use this renderer in the same logical space.
struct MarkGeometry {
    let mark: Mark
    let path = UIBezierPath()
    var label: NSAttributedString?
    var bounds: CGRect { path.bounds }
    var weight: CGFloat { 5 * mark.size.factor }

    init(_ m: Mark, canvas: CGSize) {
        mark = m
        guard let first = m.points.first, let last = m.points.last else { return }
        let start = canvas.location(first)
        let end = canvas.location(last)
        let dx = end.x - start.x
        let dy = end.y - start.y
        switch m.kind {
        case .oval:
            path.append(UIBezierPath(ovalIn: CGRect(x: start.x, y: start.y, width: dx, height: dy).standardized))
        case .arrow:
            path.move(to: start)
            path.addLine(to: end)
            let length = min(26 * m.size.factor, hypot(dx, dy) * 0.45)
            for angle in [atan2(dy, dx) - 0.5, atan2(dy, dx) + 0.5] {
                path.move(to: end)
                path.addLine(to: CGPoint(x: end.x - length * cos(angle), y: end.y - length * sin(angle)))
            }
        case .pen:
            path.move(to: start)
            for point in m.points.dropFirst() { path.addLine(to: canvas.location(point)) }
        case .text:
            let width = min(canvas.width * 0.82, 640)
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byWordWrapping
            var fontSize = 25 * m.size.factor
            var measured: CGRect
            repeat {
                label = NSAttributedString(
                    string: m.text,
                    attributes: [
                        .foregroundColor: m.ink.color, .paragraphStyle: style,
                        .font: UIFont.systemFont(ofSize: fontSize, weight: .bold),
                    ])
                measured =
                    label!.boundingRect(
                        with: CGSize(width: width, height: .greatestFiniteMagnitude),
                        options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil
                    ).integral
                fontSize *= 0.9
            } while measured.height > canvas.height - 32 && fontSize > 2
            let w = min(canvas.width, measured.width + 24)
            let h = min(canvas.height, measured.height + 16)
            let rect = CGRect(
                x: max(0, min(canvas.width - w, start.x - w / 2)),
                y: max(0, min(canvas.height - h, start.y - h / 2)), width: w, height: h)
            path.append(UIBezierPath(roundedRect: rect, cornerRadius: 9))
        }
    }

    func hit(_ p: CGPoint, tolerance: CGFloat) -> Bool {
        if label != nil { return bounds.insetBy(dx: -4, dy: -4).contains(p) }
        return path.cgPath.copy(
            strokingWithWidth: max(2 * tolerance, weight + 10), lineCap: .round,
            lineJoin: .round, miterLimit: 1
        ).contains(p)
    }

    func draw() {
        if let label {
            mark.ink.contrast.withAlphaComponent(0.88).setFill()
            path.fill()
            label.draw(
                with: bounds.insetBy(dx: 11, dy: 7), options: [.usesLineFragmentOrigin, .usesFontLeading],
                context: nil)
        } else {
            path.lineJoinStyle = .round
            path.lineCapStyle = .round
            mark.ink.contrast.withAlphaComponent(0.85).setStroke()
            path.lineWidth = weight + 3
            path.stroke()
            mark.ink.color.setStroke()
            path.lineWidth = weight
            path.stroke()
        }
    }

    static func draw(_ marks: [Mark], in size: CGSize, selected: UUID? = nil) {
        guard size.width > 0, size.height > 0, let context = UIGraphicsGetCurrentContext() else { return }
        let canvas = size.drawingSpace
        context.saveGState()
        context.scaleBy(x: size.width / canvas.width, y: size.height / canvas.height)
        for mark in marks {
            let shape = mark.geometry(canvas)
            shape.draw()
            if selected == mark.id {
                let selection = UIBezierPath(roundedRect: shape.bounds.insetBy(dx: -8, dy: -8), cornerRadius: 5)
                UIColor.black.withAlphaComponent(0.8).setStroke()
                selection.lineWidth = 2
                selection.stroke()
                UIColor.white.setStroke()
                selection.setLineDash([7, 4], count: 2, phase: 0)
                selection.stroke()
            }
        }
        context.restoreGState()
    }

    static func png(_ original: UIImage, marks: [Mark]) throws -> Data {
        try Mark.validate(marks)
        let format = UIGraphicsImageRendererFormat()
        format.opaque = true
        format.scale = 1
        return UIGraphicsImageRenderer(size: original.size, format: format).pngData { _ in
            original.draw(at: .zero)
            draw(marks, in: original.size)
        }
    }
}

struct MarkupDraft {
    private(set) var marks: [Mark]
    private var past = [[Mark]]()
    private var future = [[Mark]]()
    var selection: UUID?
    var ink: Ink = .yellow
    var size: MarkSize = .medium
    var selected: Mark? { marks.first { $0.id == selection } }
    var canUndo: Bool { !past.isEmpty }
    var canRedo: Bool { !future.isEmpty }

    init(_ marks: [Mark]) { self.marks = marks }

    mutating func select(_ mark: Mark?) {
        selection = mark?.id
        if let mark {
            ink = mark.ink
            size = mark.size
        }
    }

    func hit(_ p: CGPoint, in size: CGSize) -> Mark? {
        let space = size.drawingSpace
        let location = space.location(p)
        let tolerance = min(42, max(10, 13 * space.width / size.width))
        return marks.last { $0.geometry(space).hit(location, tolerance: tolerance) }
            ?? marks.last { $0.kind == .oval && $0.geometry(space).path.contains(location) }
    }

    func preview(_ mark: Mark?) -> [Mark] {
        guard let mark else { return marks }
        if marks.contains(where: { $0.id == mark.id }) { return marks.map { $0.id == mark.id ? mark : $0 } }
        return marks + [mark]
    }

    private mutating func replace(_ next: [Mark]) {
        guard next != marks else { return }
        past.append(marks)
        if past.count > 50 { past.removeFirst() }
        marks = next
        future.removeAll()
    }
    mutating func commit(_ mark: Mark) {
        replace(preview(mark))
        select(mark)
    }
    mutating func delete() {
        replace(marks.filter { $0.id != selection })
        selection = nil
    }
    mutating func undo() {
        guard let previous = past.popLast() else { return }
        future.append(marks)
        marks = previous
        selection = nil
    }
    mutating func redo() {
        guard let next = future.popLast() else { return }
        past.append(marks)
        marks = next
        selection = nil
    }
}
