import SceneKit
import SwiftUI

@MainActor
final class DeskModel: ObservableObject {
  let view = SCNView()
  @Published var selection = ""
  @Published var message: String?
  @Published var layers = [String]()
  @Published var hidden = Set<String>()
  @Published var time = 0.0
  @Published var playing = false
  private var nodes = [SCNNode]()
  private var point = [Float]()
  private var tap: UITapGestureRecognizer?
  var anchor: [String: String] {
    let camera = view.pointOfView?.presentation.simdWorldTransform ?? matrix_identity_float4x4
    let array = (0..<4).flatMap { i in (0..<4).map { j in camera[i][j] } }
    return [
      "camera": array.map { String($0) }.joined(separator: ","), "object": selection,
      "point": point.map { String($0) }.joined(separator: ","), "seconds": String(view.sceneTime),
      "hidden": hidden.sorted().joined(separator: "|"),
    ]
  }
  func restore(_ fields: [String: String]) {
    let values = (fields["camera"] ?? "").split(separator: ",").compactMap { Float($0) }
    guard values.count == 16, values.allSatisfy(\.isFinite) else { return }
    var m = matrix_identity_float4x4
    for i in 0..<4 { for j in 0..<4 { m[i][j] = values[4 * i + j] } }
    view.pointOfView?.simdWorldTransform = m
    selection = fields["object"] ?? ""
    hidden = Set((fields["hidden"] ?? "").split(separator: "|").map(String.init))
    point = (fields["point"] ?? "").split(separator: ",").compactMap { Float($0) }
    playing = false
    view.isPlaying = false
    if let t = Double(fields["seconds"] ?? ""), t.isFinite {
      time = t
      view.sceneTime = t
    }
    update()
  }
  func update() {
    for (i, node) in nodes.enumerated() { node.isHidden = hidden.contains(layers[i]) }
  }
  func load(_ url: URL) {
    do {
      let scene =
        try url.pathExtension == "glb"
        ? MeshImport.scene(url) : SCNScene(url: url, options: [.checkConsistency: true])
      view.autoenablesDefaultLighting = true
      view.backgroundColor = .black
      nodes = []
      scene.rootNode.enumerateChildNodes { node, _ in
        if node.geometry != nil { self.nodes.append(node) }
      }
      guard !nodes.isEmpty else {
        throw ReviewError("No visible mesh. Supply a prepared model or turntable.")
      }
      layers = nodes.enumerated().map { "\($0.offset + 1) · " + ($0.element.name ?? "Mesh") }
      let camera = SCNNode()
      camera.camera = SCNCamera()
      camera.camera?.automaticallyAdjustsZRange = true
      let box = scene.rootNode.boundingBox
      let center = SCNVector3(
        (box.min.x + box.max.x) / 2, (box.min.y + box.max.y) / 2, (box.min.z + box.max.z) / 2)
      let span = max(0.01, max(box.max.x - box.min.x, box.max.y - box.min.y, box.max.z - box.min.z))
      let side = box.max.z - box.min.z > box.max.x - box.min.x
      camera.camera?.fieldOfView = 45
      camera.position = SCNVector3(
        center.x + span * (side ? 0.96 : 0.35),
        center.y + span * 0.67, center.z + span * (side ? 0.35 : 0.96))
      camera.look(at: center)
      scene.rootNode.addChildNode(camera)
      view.scene = scene
      view.pointOfView = camera
      view.allowsCameraControl = true
      view.defaultCameraController.target = center
      if tap == nil {
        let gesture = UITapGestureRecognizer(target: self, action: #selector(pick(_:)))
        tap = gesture
        view.addGestureRecognizer(gesture)
      }
      message = nil
    } catch { message = error.localizedDescription }
  }
  @objc func pick(_ tap: UITapGestureRecognizer) {
    if let hit = view.hitTest(tap.location(in: view), options: nil).first,
      let i = nodes.firstIndex(of: hit.node)
    {
      selection = layers[i]
      point = [hit.localCoordinates.x, hit.localCoordinates.y, hit.localCoordinates.z]
    }
  }
}

private struct SpatialCanvas: UIViewRepresentable {
  let model: DeskModel
  func makeUIView(context: Context) -> SCNView { model.view }
  func updateUIView(_ view: SCNView, context: Context) {}
}

struct DeskModelView: View {
  @ObservedObject var model: DeskModel
  let url: URL
  @State private var showLayers = false
  @State private var search = ""
  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      SpatialCanvas(model: model).frame(height: 380).clipShape(RoundedRectangle(cornerRadius: 14))
      Text(
        model.message
          ?? (model.selection.isEmpty
            ? "Drag to orbit, pinch to zoom, tap to identify." : model.selection)
      ).font(.footnote)
      HStack {
        Button("Layers") { showLayers = true }
        Spacer()
        Button(model.playing ? "Pause" : "Animate") {
          model.playing.toggle()
          model.view.isPlaying = model.playing
        }
        Button("Reset view") {
          model.hidden = []
          model.selection = ""
          model.load(url)
        }
      }
    }.sheet(isPresented: $showLayers) {
      NavigationStack {
        List {
          Button("Show all") {
            model.hidden = []
            model.update()
          }
          if !model.selection.isEmpty {
            Button("Isolate selected object") {
              model.hidden = Set(model.layers).subtracting([model.selection])
              model.update()
            }
          }
          ForEach(
            model.layers.filter { search.isEmpty || $0.localizedCaseInsensitiveContains(search) },
            id: \.self
          ) { name in
            Button {
              if !model.hidden.insert(name).inserted { model.hidden.remove(name) }
              model.update()
            } label: {
              Label(name, systemImage: model.hidden.contains(name) ? "eye.slash" : "eye")
            }
          }
        }.searchable(text: $search).navigationTitle("Layers")
          .toolbar { Button("Done") { showLayers = false } }
      }
    }.task { model.load(url) }.onDisappear { model.view.isPlaying = false }
  }
}
