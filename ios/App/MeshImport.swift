import SceneKit

// A bounded geometry preview for self-contained GLB 2 triangle meshes.
// External resources, skins, textures and animation require a prepared USDZ.
enum MeshImport {
  private struct Document: Decodable {
    struct View: Decodable {
      let buffer, byteLength: Int
      let byteOffset, byteStride: Int?
    }
    struct Accessor: Decodable {
      let bufferView, count, componentType: Int
      let byteOffset: Int?
      let type: String
    }
    struct Part: Decodable {
      let attributes: [String: Int]
      let indices, mode, material: Int?
    }
    struct Mesh: Decodable {
      let primitives: [Part]
      let name: String?
    }
    struct Node: Decodable {
      let mesh: Int?
      let name: String?
      let children: [Int]?
      let translation, rotation, scale, matrix: [Float]?
    }
    struct Scene: Decodable { let nodes: [Int] }
    struct Material: Decodable {
      struct PBR: Decodable { let baseColorFactor: [CGFloat]? }
      let pbrMetallicRoughness: PBR?
    }
    let scene: Int?
    let scenes: [Scene]
    let nodes: [Node]
    let meshes: [Mesh]
    let bufferViews: [View]
    let accessors: [Accessor]
    let materials: [Material]?
  }

  static func scene(_ url: URL) throws -> SCNScene {
    let invalid = ReviewError("Use a self-contained GLB 2 triangle mesh or a prepared USDZ.")
    guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
      (28...128_000_000).contains(size)
    else { throw invalid }
    let raw = try Data(contentsOf: url, options: .mappedIfSafe)
    func word(_ i: Int) throws -> Int {
      guard i >= 0, i <= raw.count - 4 else { throw invalid }
      return raw.withUnsafeBytes {
        Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: i, as: UInt32.self)))
      }
    }
    guard try word(0) == 0x4654_6C67, try word(4) == 2, try word(8) == raw.count,
      try word(16) == 0x4E4F_534A
    else { throw invalid }
    let split = try word(12) + 20
    let start = split + 8
    guard split < 16_000_000, try word(split + 4) == 0x004E_4942,
      try word(split) == raw.count - start
    else { throw invalid }
    let json = raw.subdata(in: 20..<split)
    guard let meta = try JSONSerialization.jsonObject(with: json) as? OTObject,
      ["animations", "skins", "textures", "images", "extensionsRequired"].allSatisfy({
        meta[$0] == nil
      }),
      let buffers = meta["buffers"] as? [OTObject], buffers.count == 1, buffers[0]["uri"] == nil
    else { throw invalid }
    let d = try JSONDecoder().decode(Document.self, from: json)
    var budget = 96_000_000
    func data(_ i: Int, vector: Bool) throws -> (Data, Int, Int) {
      guard d.accessors.indices.contains(i) else { throw invalid }
      let a = d.accessors[i]
      guard d.bufferViews.indices.contains(a.bufferView), (1...6_000_000).contains(a.count),
        vector
          ? a.type == "VEC3" && a.componentType == 5126
          : a.type == "SCALAR" && [5121, 5123, 5125].contains(a.componentType)
      else { throw invalid }
      let v = d.bufferViews[a.bufferView]
      let offset = v.byteOffset ?? 0
      let delta = a.byteOffset ?? 0
      let unit = vector ? 12 : a.componentType == 5121 ? 1 : a.componentType == 5123 ? 2 : 4
      let stride = v.byteStride ?? unit
      guard v.buffer == 0, (0...raw.count).contains(offset), (0...raw.count).contains(delta),
        (unit...252).contains(stride), v.byteLength <= raw.count - start - offset,
        delta + (a.count - 1) * stride + unit <= v.byteLength, a.count * unit <= budget
      else { throw invalid }
      budget -= a.count * unit
      let base = start + offset + delta
      var result = Data(capacity: a.count * unit)
      if unit == stride {
        result = raw.subdata(in: base..<(base + a.count * unit))
      } else {
        for j in 0..<a.count {
          let pos = base + j * stride
          result.append(raw[pos..<(pos + unit)])
        }
      }
      return (result, a.count, unit)
    }
    let result = SCNScene()
    var seen = Set<Int>()
    var parts = 0
    func build(_ i: Int, depth: Int) throws -> SCNNode {
      guard d.nodes.indices.contains(i), depth < 64, seen.count < 5000, seen.insert(i).inserted
      else { throw invalid }
      let n = d.nodes[i]
      let node = SCNNode()
      if let v = n.matrix {
        guard v.count == 16 else { throw invalid }
        var m = matrix_identity_float4x4
        for j in 0..<16 { m[j / 4][j % 4] = v[j] }
        node.simdTransform = m
      }
      if let v = n.translation, v.count == 3 { node.simdPosition = SIMD3(v) }
      if let v = n.scale, v.count == 3 { node.simdScale = SIMD3(v) }
      if let v = n.rotation, v.count == 4 { node.simdOrientation = simd_quatf(vector: SIMD4(v)) }
      if let id = n.mesh {
        guard d.meshes.indices.contains(id) else { throw invalid }
        let mesh = d.meshes[id]
        for p in mesh.primitives {
          parts += 1
          guard parts < 5000, (p.mode ?? 4) == 4, let pos = p.attributes["POSITION"] else {
            throw invalid
          }
          let (vertices, count, _) = try data(pos, vector: true)
          guard
            vertices.withUnsafeBytes({
              $0.bindMemory(to: Float.self).allSatisfy { $0.isFinite && abs($0) < 1e12 }
            })
          else { throw invalid }
          var sources = [
            SCNGeometrySource(
              data: vertices, semantic: .vertex, vectorCount: count, usesFloatComponents: true,
              componentsPerVector: 3, bytesPerComponent: 4, dataOffset: 0, dataStride: 12)
          ]
          if let normal = p.attributes["NORMAL"] {
            let (rawNormals, len, _) = try data(normal, vector: true)
            guard len == count else { throw invalid }
            sources.append(
              SCNGeometrySource(
                data: rawNormals, semantic: .normal, vectorCount: count, usesFloatComponents: true,
                componentsPerVector: 3, bytesPerComponent: 4, dataOffset: 0, dataStride: 12))
          }
          let element: SCNGeometryElement
          if let index = p.indices {
            let (indices, len, width) = try data(index, vector: false)
            guard len % 3 == 0 else { throw invalid }
            for j in 0..<len {
              var value = 0
              for k in 0..<width { value |= Int(indices[j * width + k]) << (8 * k) }
              guard value < count else { throw invalid }
            }
            element = SCNGeometryElement(
              data: indices, primitiveType: .triangles, primitiveCount: len / 3,
              bytesPerIndex: width)
          } else {
            guard count % 3 == 0 else { throw invalid }
            element = SCNGeometryElement(
              indices: (0..<count).map(Int32.init), primitiveType: .triangles)
          }
          let geometry = SCNGeometry(sources: sources, elements: [element])
          let material = SCNMaterial()
          material.isDoubleSided = true
          if let id = p.material, let materials = d.materials, materials.indices.contains(id),
            let c = materials[id].pbrMetallicRoughness?.baseColorFactor, c.count == 4
          {
            material.diffuse.contents = UIColor(red: c[0], green: c[1], blue: c[2], alpha: c[3])
          }
          geometry.materials = [material]
          let child = SCNNode(geometry: geometry)
          child.name = n.name ?? mesh.name
          node.addChildNode(child)
        }
      }
      for child in n.children ?? [] { node.addChildNode(try build(child, depth: depth + 1)) }
      return node
    }
    let scene = d.scene ?? 0
    guard d.scenes.indices.contains(scene) else { throw invalid }
    for i in d.scenes[scene].nodes { result.rootNode.addChildNode(try build(i, depth: 0)) }
    return result
  }
}
