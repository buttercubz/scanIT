import AppKit
import RealityKit
import ScanCore
import SwiftUI

/// Malla lista para el visor: la misma geometría del OBJ que se usa para calibrar y exportar STL,
/// así los puntos elegidos en pantalla están en el mismo sistema de coordenadas que el STL.
struct LoadedModel: @unchecked Sendable {
    var obj: OBJModel
    var rays: RayMesh
    var center: SIMD3<Float>
    var radius: Float
}

enum MeshEntityBuilder {
    static func load(_ url: URL) async throws -> LoadedModel {
        try await Task.detached(priority: .userInitiated) {
            let obj = try OBJReader.read(url: url, includeTexturing: true)
            let b = obj.mesh.bounds
            return LoadedModel(obj: obj, rays: RayMesh(mesh: obj.mesh), center: (b.min + b.max) / 2,
                               radius: max(1e-4, simd_length(b.max - b.min) / 2))
        }.value
    }

    /// Geometría lista para RealityKit.
    struct RenderMesh: Sendable {
        var positions: [SIMD3<Float>]
        var uvs: [SIMD2<Float>]
        var normals: [SIMD3<Float>]
        var indices: [UInt32]
        var hasUV: Bool
    }

    /// Une vértice + UV en vértices de render (RealityKit necesita una UV por vértice) y crea un material por `usemtl`.
    /// El trabajo pesado (millones de búsquedas en un diccionario con mallas grandes) va fuera del hilo principal.
    @MainActor
    static func entity(for model: LoadedModel) async throws -> ModelEntity {
        let obj = model.obj
        let render = await Task.detached(priority: .userInitiated) { renderMesh(obj) }.value
        try Task.checkCancellation()
        let hasUV = render.hasUV
        let positions = render.positions, uvs = render.uvs, normals = render.normals, indices = render.indices

        var descriptor = MeshDescriptor(name: "scan")
        descriptor.positions = MeshBuffers.Positions(positions)
        descriptor.normals = MeshBuffers.Normals(normals)
        if hasUV { descriptor.textureCoordinates = MeshBuffers.TextureCoordinates(uvs) }
        descriptor.primitives = .triangles(indices)

        var materials: [any RealityKit.Material] = []
        let usedMaterials = hasUV ? Set(obj.triangleMaterials) : []
        for (i, m) in obj.materials.enumerated() {
            if usedMaterials.contains(UInt16(i)), let url = m.diffuseTexture,
               let texture = try? await TextureResource(contentsOf: url) {
                var unlit = UnlitMaterial()
                unlit.color = .init(tint: .white, texture: .init(texture))
                materials.append(unlit)
            } else {
                materials.append(SimpleMaterial(color: .init(white: 0.75, alpha: 1), roughness: 0.6, isMetallic: false))
            }
        }
        if hasUV, obj.triangleMaterials.count == indices.count / 3 {
            descriptor.materials = .perFace(obj.triangleMaterials.map(UInt32.init))
        } else {
            materials = [materials.first ?? SimpleMaterial(color: .gray, isMetallic: false)]
        }
        let mesh = try await MeshResource(from: [descriptor])
        return ModelEntity(mesh: mesh, materials: materials)
    }

    nonisolated static func renderMesh(_ obj: OBJModel) -> RenderMesh {
        let hasUV = !obj.uvs.isEmpty && obj.cornerUVIndices.count == obj.mesh.indices.count
        var positions: [SIMD3<Float>] = []
        var uvs: [SIMD2<Float>] = []
        var indices: [UInt32] = []
        indices.reserveCapacity(obj.mesh.indices.count)
        if hasUV {
            var remap: [UInt64: UInt32] = [:]
            for (corner, v) in obj.mesh.indices.enumerated() {
                let t = obj.cornerUVIndices[corner]
                let key = UInt64(v) << 32 | UInt64(t)
                if let existing = remap[key] {
                    indices.append(existing)
                } else {
                    let new = UInt32(positions.count)
                    remap[key] = new
                    positions.append(obj.mesh.positions[Int(v)])
                    uvs.append(t == .max ? .zero : obj.uvs[Int(t)])
                    indices.append(new)
                }
            }
        } else {
            positions = obj.mesh.positions
            indices = obj.mesh.indices
        }

        // Normales por vértice para el sombreado del modelo sin textura.
        var normals = [SIMD3<Float>](repeating: .zero, count: positions.count)
        for t in stride(from: 0, to: indices.count, by: 3) {
            let a = positions[Int(indices[t])], b = positions[Int(indices[t + 1])], c = positions[Int(indices[t + 2])]
            let n = simd_cross(b - a, c - a)
            for k in 0..<3 { normals[Int(indices[t + k])] += n }
        }
        normals = normals.map { simd_length($0) > 0 ? simd_normalize($0) : [0, 1, 0] }
        return RenderMesh(positions: positions, uvs: uvs, normals: normals, indices: indices, hasUV: hasUV)
    }
}

/// `ARView` sin AR con cámara orbital: arrastrar para girar, rueda o pellizco para acercar, clic para elegir un punto.
final class OrbitARView: ARView {
    var onPick: ((SIMD3<Float>?) -> Void)?
    var rays: RayMesh?

    private let cameraEntity = PerspectiveCamera()
    private let rig = AnchorEntity(world: .zero)
    private let light = DirectionalLight()
    private var target: SIMD3<Float> = .zero
    private var distance: Float = 1
    /// Radio del modelo: el zoom se acota entre casi tocarlo y verlo pequeño (sin atravesarlo ni perderlo de vista).
    private var modelRadius: Float = 1
    private var yaw: Float = .pi / 5
    private var pitch: Float = 0.35
    private var dragDistance: CGFloat = 0
    /// Por debajo de este recorrido (puntos) un gesto cuenta como clic, no como giro.
    private let clickTolerance: CGFloat = 4
    private var markerEntities: [ModelEntity] = []
    private var modelEntity: Entity?

    required init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        environment.background = .color(.windowBackgroundColor)
        light.light.intensity = 2500
        rig.addChild(cameraEntity)
        rig.addChild(light)
        scene.addAnchor(rig)
        updateCamera()
    }

    @MainActor required dynamic init?(coder decoder: NSCoder) {
        fatalError("init(coder:) no se usa")
    }

    func show(_ entity: Entity, center: SIMD3<Float>, radius: Float) {
        modelEntity?.removeFromParent()
        modelEntity = entity
        rig.addChild(entity)
        target = center
        modelRadius = radius
        distance = radius * 3
        cameraEntity.camera.near = radius * 0.01
        cameraEntity.camera.far = radius * 100
        updateCamera()
    }

    func setMarkers(_ points: [SIMD3<Float>], radius: Float) {
        markerEntities.forEach { $0.removeFromParent() }
        let colors: [NSColor] = [.systemRed, .systemBlue]
        markerEntities = points.enumerated().map { i, p in
            let m = ModelEntity(mesh: .generateSphere(radius: radius * 0.03), materials: [UnlitMaterial(color: colors[i % 2])])
            m.position = p
            rig.addChild(m)
            return m
        }
    }

    private func updateCamera() {
        pitch = max(-1.5, min(1.5, pitch))
        distance = max(modelRadius * 0.15, min(modelRadius * 20, distance))
        let offset = SIMD3<Float>(cos(pitch) * sin(yaw), sin(pitch), cos(pitch) * cos(yaw)) * distance
        cameraEntity.look(at: target, from: target + offset, relativeTo: nil)
        light.look(at: target, from: target + offset + SIMD3(0, distance, 0), relativeTo: nil)
    }

    override func mouseDown(with event: NSEvent) { dragDistance = 0 }

    override func mouseDragged(with event: NSEvent) {
        dragDistance += hypot(event.deltaX, event.deltaY)
        guard dragDistance > clickTolerance else { return }
        yaw -= Float(event.deltaX) * 0.01
        pitch += Float(event.deltaY) * 0.01
        updateCamera()
    }

    override func mouseUp(with event: NSEvent) {
        guard dragDistance <= clickTolerance, let rays else { return }
        let p = convert(event.locationInWindow, from: nil)
        guard let ray = ray(through: p) else { onPick?(nil); return }
        onPick?(rays.intersect(origin: ray.origin, direction: ray.direction)?.point)
    }

    override func scrollWheel(with event: NSEvent) {
        distance *= exp(Float(-event.scrollingDeltaY) * 0.01)
        updateCamera()
    }

    override func magnify(with event: NSEvent) {
        distance /= Float(1 + event.magnification)
        updateCamera()
    }
}

struct ModelViewer: NSViewRepresentable {
    var model: LoadedModel?
    var entity: ModelEntity?
    var markers: [SIMD3<Float>]
    var onPick: (SIMD3<Float>?) -> Void

    final class Coordinator {
        var shownEntity: ObjectIdentifier?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> OrbitARView { OrbitARView(frame: .zero) }

    func updateNSView(_ view: OrbitARView, context: Context) {
        view.onPick = onPick
        view.rays = model?.rays
        if let entity, let model, context.coordinator.shownEntity != ObjectIdentifier(entity) {
            view.show(entity, center: model.center, radius: model.radius)
            context.coordinator.shownEntity = ObjectIdentifier(entity)
        }
        view.setMarkers(markers, radius: model?.radius ?? 0.05)
    }
}
