import AppKit
import RealityKit
import ReconEngine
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

/// Texturas del visor: la malla entera y la pieza aislada usan la misma, y a 4096 px como mucho. Una de 8192 ocupa 340 MB sin
/// comprimir, y se cargaba dos veces por escaneo.
@MainActor
enum TextureStore {
    nonisolated static let maxSide = 4096
    private final class Weak { weak var texture: TextureResource?; init(_ t: TextureResource) { texture = t } }
    private static var known: [String: Weak] = [:]

    static func load(_ url: URL) async throws -> TextureResource {
        let date = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        let key = "\(url.path)|\(date?.timeIntervalSince1970 ?? 0)"
        if let hit = known[key]?.texture { return hit }
        known = known.filter { $0.value.texture != nil }
        let image = await Task.detached(priority: .userInitiated) { () -> CGImage? in
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let p = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  max(p[kCGImagePropertyPixelWidth] as? Int ?? 0, p[kCGImagePropertyPixelHeight] as? Int ?? 0) > maxSide else { return nil }
            return CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: maxSide,
                                                                   kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        }.value
        // Comprimida en la GPU (ASTC): la cuarta parte de memoria, sin diferencia a la vista.
        let options = TextureResource.CreateOptions(semantic: .color, compression: .astc(blockSize: .block4x4, quality: .fast))
        let texture: TextureResource = if let image { try await TextureResource(image: image, options: options) } else { try await TextureResource(contentsOf: url, options: options) }
        known[key] = Weak(texture)
        return texture
    }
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
        try await entities(for: model).textured
    }

    /// Entidad texturizada y la geometría de render (para las variantes sombreada y de cobertura, mismo orden de triángulos).
    @MainActor
    static func entities(for model: LoadedModel) async throws -> (textured: ModelEntity, render: RenderMesh) {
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
               let texture = try? await TextureStore.load(url) {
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
        return (ModelEntity(mesh: mesh, materials: materials), render)
    }

    /// Misma malla sin textura, sombreada en gris claro (para ver la forma real).
    @MainActor
    static func shaded(_ render: RenderMesh) async throws -> ModelEntity {
        var d = MeshDescriptor(name: "shaded")
        d.positions = MeshBuffers.Positions(render.positions)
        d.normals = MeshBuffers.Normals(render.normals)
        d.primitives = .triangles(render.indices)
        let material = SimpleMaterial(color: .init(white: 0.8, alpha: 1), roughness: 0.5, isMetallic: false)
        return ModelEntity(mesh: try await MeshResource(from: [d]), materials: [material])
    }

    /// Mapa de cobertura: rojo sin cámaras, naranja 1–2, verde 3 o más.
    @MainActor
    static func coverage(_ render: RenderMesh, views: [UInt8]) async throws -> ModelEntity {
        var d = MeshDescriptor(name: "coverage")
        d.positions = MeshBuffers.Positions(render.positions)
        d.normals = MeshBuffers.Normals(render.normals)
        d.primitives = .triangles(render.indices)
        let n = render.indices.count / 3
        d.materials = .perFace((0..<n).map { t in
            let v = t < views.count ? views[t] : 0
            return v == 0 ? 0 : v < 3 ? 1 : 2
        })
        let materials: [any RealityKit.Material] = [
            SimpleMaterial(color: .systemRed, roughness: 0.6, isMetallic: false),
            SimpleMaterial(color: .systemOrange, roughness: 0.6, isMetallic: false),
            SimpleMaterial(color: .systemGreen, roughness: 0.6, isMetallic: false),
        ]
        return ModelEntity(mesh: try await MeshResource(from: [d]), materials: materials)
    }

    /// La pieza tal como sale en el STL (recortada), en el color de acento.
    @MainActor
    static func isolated(_ mesh: TriangleMesh) async throws -> ModelEntity {
        let split = await Task.detached(priority: .userInitiated) { creased(mesh) }.value
        var d = MeshDescriptor(name: "isolated")
        d.positions = MeshBuffers.Positions(split.positions)
        d.normals = MeshBuffers.Normals(split.normals)
        d.primitives = .triangles(split.indices)
        // El mismo gris que «Forma»: todas las vistas de la pieza se ven igual (antes la aislada salía azulada).
        let material = SimpleMaterial(color: .init(white: 0.8, alpha: 1), roughness: 0.5, isMetallic: false)
        return ModelEntity(mesh: try await MeshResource(from: [d]), materials: [material])
    }

    /// La pieza pintada según lo que cambió: naranja, añadido; azul, quitado; gris, igual.
    @MainActor
    static func change(_ d: Evolution.Difference) async throws -> ModelEntity {
        let (split, faces) = await Task.detached(priority: .userInitiated) { () -> ((positions: [SIMD3<Float>], normals: [SIMD3<Float>], indices: [UInt32]), [UInt32]) in
            let steps: [Float] = [-1, -0.4, -0.15, 0.15, 0.4, 1]
            return (creased(d.mesh), d.distances.map { v in UInt32(steps.firstIndex { v < $0 } ?? steps.count) })
        }.value
        var m = MeshDescriptor(name: "change")
        m.positions = MeshBuffers.Positions(split.positions)
        m.normals = MeshBuffers.Normals(split.normals)
        m.primitives = .triangles(split.indices)
        m.materials = .perFace(faces)
        let colors: [NSColor] = [.init(red: 0.05, green: 0.25, blue: 0.85, alpha: 1), .init(red: 0.25, green: 0.5, blue: 1, alpha: 1), .init(red: 0.6, green: 0.75, blue: 1, alpha: 1),
                                 .init(white: 0.8, alpha: 1),
                                 .init(red: 1, green: 0.8, blue: 0.5, alpha: 1), .init(red: 1, green: 0.6, blue: 0.15, alpha: 1), .init(red: 0.95, green: 0.35, blue: 0, alpha: 1)]
        return ModelEntity(mesh: try await MeshResource(from: [m]), materials: colors.map { SimpleMaterial(color: $0, roughness: 0.6, isMetallic: false) })
    }

    /// Normales suaves en las curvas y separadas en las aristas vivas (más de 35°): suavizándolas todas, una pieza de caras planas
    /// con pocos triángulos salía con sombras raras, como de goma.
    nonisolated static func creased(_ mesh: TriangleMesh, degrees: Float = 35) -> (positions: [SIMD3<Float>], normals: [SIMD3<Float>], indices: [UInt32]) {
        let limit = cos(degrees * .pi / 180), n = mesh.positions.count, count = mesh.indices.count / 3
        var faces = [SIMD3<Float>](repeating: .zero, count: count), units = faces
        var start = [Int32](repeating: 0, count: n + 1)
        for t in 0..<count {
            let i = (Int(mesh.indices[3 * t]), Int(mesh.indices[3 * t + 1]), Int(mesh.indices[3 * t + 2]))
            faces[t] = simd_cross(mesh.positions[i.1] - mesh.positions[i.0], mesh.positions[i.2] - mesh.positions[i.0])
            let l = simd_length(faces[t])
            units[t] = l > 0 ? faces[t] / l : .zero
            for v in [i.0, i.1, i.2] { start[v + 1] += 1 }
        }
        for v in 0..<n { start[v + 1] += start[v] }
        var fill = start, around = [Int32](repeating: 0, count: 3 * count)
        for t in 0..<count { for k in 0..<3 { let v = Int(mesh.indices[3 * t + k]); around[Int(fill[v])] = Int32(t); fill[v] += 1 } }
        var positions: [SIMD3<Float>] = [], normals: [SIMD3<Float>] = [], indices = [UInt32](repeating: 0, count: 3 * count)
        positions.reserveCapacity(n); normals.reserveCapacity(n)
        // Las copias de cada vértice, una por normal distinta.
        var copies = [[UInt32]](repeating: [], count: n)
        for t in 0..<count { for k in 0..<3 {
            let v = Int(mesh.indices[3 * t + k])
            var sum = SIMD3<Float>.zero
            for r in start[v]..<start[v + 1] { let q = Int(around[Int(r)]); if simd_dot(units[q], units[t]) >= limit { sum += faces[q] } }
            let l = simd_length(sum), normal = l > 0 ? sum / l : units[t]
            if let same = copies[v].first(where: { simd_dot(normals[Int($0)], normal) > 0.9995 }) {
                indices[3 * t + k] = same
            } else {
                let id = UInt32(positions.count)
                positions.append(mesh.positions[v]); normals.append(normal == .zero ? [0, 1, 0] : normal)
                copies[v].append(id)
                indices[3 * t + k] = id
            }
        } }
        return (positions, normals, indices)
    }

    /// Una malla sin textura como geometría de render (normales suavizadas por vértice).
    nonisolated static func renderMesh(_ mesh: TriangleMesh) -> RenderMesh {
        var normals = [SIMD3<Float>](repeating: .zero, count: mesh.positions.count)
        for t in stride(from: 0, to: mesh.indices.count - 2, by: 3) {
            let a = mesh.positions[Int(mesh.indices[t])], b = mesh.positions[Int(mesh.indices[t + 1])], c = mesh.positions[Int(mesh.indices[t + 2])]
            let n = simd_cross(b - a, c - a)
            for k in 0..<3 { normals[Int(mesh.indices[t + k])] += n }
        }
        return RenderMesh(positions: mesh.positions, uvs: [], normals: normals.map { simd_length($0) > 0 ? simd_normalize($0) : [0, 1, 0] },
                          indices: mesh.indices, hasUV: false)
    }

    nonisolated static func renderMesh(_ obj: OBJModel) -> RenderMesh {
        let hasUV = !obj.uvs.isEmpty && obj.cornerUVIndices.count == obj.mesh.indices.count
        var positions: [SIMD3<Float>] = []
        var uvs: [SIMD2<Float>] = []
        var indices: [UInt32] = []
        /// Vértice de la malla del que sale cada vértice de render.
        var origin: [UInt32] = []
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
                    origin.append(v)
                    indices.append(new)
                }
            }
        } else {
            positions = obj.mesh.positions
            indices = obj.mesh.indices
            origin = (0..<UInt32(positions.count)).map { $0 }
        }

        // Normales por vértice DE LA MALLA (no del render, que se parte en las costuras de la textura): con «Forma» las
        // costuras salían como líneas de sombra que no son de la pieza.
        var meshNormals = [SIMD3<Float>](repeating: .zero, count: obj.mesh.positions.count)
        let m = obj.mesh
        for t in stride(from: 0, to: m.indices.count - 2, by: 3) {
            let a = m.positions[Int(m.indices[t])], b = m.positions[Int(m.indices[t + 1])], c = m.positions[Int(m.indices[t + 2])]
            let n = simd_cross(b - a, c - a)
            for k in 0..<3 { meshNormals[Int(m.indices[t + k])] += n }
        }
        let normals = origin.map { o -> SIMD3<Float> in
            let n = meshNormals[Int(o)]
            return simd_length(n) > 0 ? simd_normalize(n) : [0, 1, 0]
        }
        return RenderMesh(positions: positions, uvs: uvs, normals: normals, indices: indices, hasUV: hasUV)
    }
}

/// `ARView` sin AR con cámara orbital: arrastrar para girar, ⌥ + arrastrar (o botón derecho) para desplazar, rueda o
/// pellizco para acercar, clic para elegir un punto. Con el teclado: flechas para girar (⌥ + flechas desplaza), + y −
/// para acercar y alejar.
final class OrbitARView: ARView {
    /// Vistas rápidas (alrededor de la vertical del modelo).
    enum Preset: CaseIterable {
        case front, right, top, iso
        var title: String {
            switch self {
            case .front: "Frente"
            case .right: "Lado"
            case .top: "Arriba"
            case .iso: "Iso"
            }
        }
        var angles: (yaw: Float, pitch: Float) {
            switch self {
            case .front: (0, 0.08)
            case .right: (.pi / 2, 0.08)
            case .top: (0, 1.5)
            case .iso: (.pi / 5, 0.35)
            }
        }
    }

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
    /// Lo que muestran los marcadores: `updateNSView` llega muchas veces por segundo (p. ej. con el progreso) y no hay
    /// que rehacer las esferas si no cambiaron.
    private var shownMarkers: [SIMD3<Float>] = []
    private var shownMarkerRadius: Float = 0
    /// Centro encuadrado: «Encuadrar» vuelve aquí aunque se haya desplazado la vista.
    private var framedCenter: SIMD3<Float> = .zero
    /// Vertical alrededor de la que se gira (la de la cama, no siempre la Y del modelo).
    private var up: SIMD3<Float> = [0, 1, 0]
    private var orbit: OrbitFrame?
    private var modelEntity: Entity?
    private var overlayEntity: Entity?

    /// Avisa de que la vista va a cambiar (cámara, modelo, capas, tamaño): el contenedor la vuelve a poner en la ventana.
    var onActivity: (() -> Void)?

    private func wake() { onActivity?() }

    required init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        applyBackground()
        light.light.intensity = 2500
        rig.addChild(cameraEntity)
        rig.addChild(light)
        scene.addAnchor(rig)
        updateCamera()
    }



    @MainActor required dynamic init?(coder decoder: NSCoder) {
        fatalError("init(coder:) no se usa")
    }

    func show(_ entity: Entity) {
        modelEntity?.removeFromParent()
        modelEntity = entity
        rig.addChild(entity)
        wake()
    }

    /// Eje y encuadre del giro. Cambiar de capa o retocar la malla no mueve la cámara; otro modelo (u otra base) sí.
    func setOrbit(_ new: OrbitFrame) {
        guard orbit.map({ !$0.isClose(to: new) }) ?? true else { return }
        orbit = new
        up = simd_normalize(new.up)
        target = new.center
        framedCenter = new.center
        modelRadius = new.radius
        distance = new.radius * 3
        cameraEntity.camera.near = new.radius * 0.01
        cameraEntity.camera.far = new.radius * 200
        updateCamera()
    }

    func setOverlay(_ entity: Entity?) {
        overlayEntity?.removeFromParent()
        overlayEntity = entity
        if let entity { rig.addChild(entity) }
        wake()
    }

    func show(_ preset: Preset) {
        (yaw, pitch) = preset.angles
        target = framedCenter
        distance = modelRadius * 3
        updateCamera()
    }

    /// Vuelve a encuadrar la pieza.
    func reframe() {
        target = framedCenter
        yaw = .pi / 5
        pitch = 0.35
        distance = modelRadius * 3
        updateCamera()
    }

    func setMarkers(_ points: [SIMD3<Float>], radius: Float) {
        guard points != shownMarkers || radius != shownMarkerRadius else { return }
        shownMarkers = points
        shownMarkerRadius = radius
        markerEntities.forEach { $0.removeFromParent() }
        let colors: [NSColor] = [.systemRed, .systemBlue]
        markerEntities = points.enumerated().map { i, p in
            let m = ModelEntity(mesh: .generateSphere(radius: radius * 0.03), materials: [UnlitMaterial(color: colors[i % 2])])
            m.position = p
            rig.addChild(m)
            return m
        }
        wake()
    }

    private func updateCamera() {
        pitch = max(-1.5, min(1.5, pitch))
        distance = max(modelRadius * 0.15, min(modelRadius * 20, distance))
        let aroundY = SIMD3<Float>(cos(pitch) * sin(yaw), sin(pitch), cos(pitch) * cos(yaw)) * distance
        let offset = simd_quatf(from: [0, 1, 0], to: up).act(aroundY)
        cameraEntity.look(at: target, from: target + offset, upVector: up, relativeTo: nil)
        light.look(at: target, from: target + offset + up * distance, upVector: up, relativeTo: nil)
        wake()
    }

    /// El fondo sigue al modo claro u oscuro (un color dinámico se resuelve al asignarlo).
    private func applyBackground() {
        var color = NSColor.windowBackgroundColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            color = NSColor.windowBackgroundColor.usingColorSpace(.sRGB) ?? .gray
        }
        environment.background = .color(color)
        wake()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyBackground()
    }

    /// Desplaza el punto de mira en el plano de la pantalla (en puntos de pantalla).
    private func pan(dx: CGFloat, dy: CGFloat) {
        let forward = simd_normalize(target - cameraEntity.position(relativeTo: nil))
        let right = simd_normalize(simd_cross(forward, self.up))
        let up = simd_cross(right, forward)
        let perPoint = distance * 0.0015
        target += (-right * Float(dx) + up * Float(dy)) * perPoint
        updateCamera()
    }

    override var acceptsFirstResponder: Bool { true }

    override func mouseDown(with event: NSEvent) {
        dragDistance = 0
        window?.makeFirstResponder(self)
        wake()
    }

    override func mouseDragged(with event: NSEvent) {
        dragDistance += hypot(event.deltaX, event.deltaY)
        guard dragDistance > clickTolerance else { return }
        if event.modifierFlags.contains(.option) {
            pan(dx: event.deltaX, dy: event.deltaY)
            return
        }
        yaw -= Float(event.deltaX) * 0.01
        pitch += Float(event.deltaY) * 0.01
        updateCamera()
    }

    override func rightMouseDragged(with event: NSEvent) { pan(dx: event.deltaX, dy: event.deltaY) }
    override func otherMouseDragged(with event: NSEvent) { pan(dx: event.deltaX, dy: event.deltaY) }

    /// Teclas que usa el visor: flechas (girar; con ⌥, desplazar) y + / − (acercar).
    static func handles(_ event: NSEvent) -> Bool {
        switch event.specialKey {
        case .leftArrow?, .rightArrow?, .upArrow?, .downArrow?: return true
        default: return ["+", "=", "-"].contains(event.charactersIgnoringModifiers ?? "")
        }
    }

    override func keyDown(with event: NSEvent) {
        let step: Float = .pi / 18 // 10°
        let panning = event.modifierFlags.contains(.option)
        switch event.specialKey {
        case .leftArrow?: panning ? pan(dx: -40, dy: 0) : { yaw += step; updateCamera() }()
        case .rightArrow?: panning ? pan(dx: 40, dy: 0) : { yaw -= step; updateCamera() }()
        case .upArrow?: panning ? pan(dx: 0, dy: -40) : { pitch -= step; updateCamera() }()
        case .downArrow?: panning ? pan(dx: 0, dy: 40) : { pitch += step; updateCamera() }()
        default:
            switch event.charactersIgnoringModifiers {
            case "+", "=": distance /= 1.2; updateCamera()
            case "-": distance *= 1.2; updateCamera()
            default: super.keyDown(with: event)
            }
        }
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

/// Contenedor del visor. RealityKit dibuja a la frecuencia de la pantalla (120 Hz), en el hilo principal, mientras la
/// vista 3D está en la ventana, aunque nada se mueva: medido, ~40 % del hilo principal con la pestaña Modelo abierta, y
/// la preferencia de fotogramas de `ARView` no lo cambia en macOS. Con la pieza quieta, el contenedor enseña una foto
/// fija y saca la vista de la ventana (deja de dibujar del todo); cualquier interacción o cambio la vuelve a poner.
final class ViewerContainer: NSView {
    let arView = OrbitARView(frame: .zero)
    private let still = PassThroughImageView()
    private var attached = false
    private var idleWork: DispatchWorkItem?
    private var revealWork: DispatchWorkItem?
    /// Cambia con cada actividad: una foto pedida antes de la última actividad ya no vale.
    private var activity = 0
    private static let idleDelay: TimeInterval = 1.2

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        for v in [arView, still] as [NSView] {
            v.frame = bounds
            v.autoresizingMask = [.width, .height]
        }
        still.imageScaling = .scaleAxesIndependently
        still.isHidden = true
        addSubview(arView)
        addSubview(still)
        attached = true
        arView.onActivity = { [weak self] in self?.activate() }
    }

    @MainActor required init?(coder: NSCoder) { fatalError("init(coder:) no se usa") }

    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { activate() } else { stop() }
    }

    func stop() {
        idleWork?.cancel()
        revealWork?.cancel()
    }

    /// Vuelve a dibujar en vivo y programa el reposo.
    func activate() {
        activity &+= 1
        if !attached {
            arView.frame = bounds
            addSubview(arView, positioned: .below, relativeTo: still)
            attached = true
            if window?.firstResponder === self { window?.makeFirstResponder(arView) }
            // La foto se queda encima hasta que la vista ha dibujado algo (sin parpadeo).
            revealWork?.cancel()
            let reveal = DispatchWorkItem { [weak self] in self?.still.isHidden = true }
            revealWork = reveal
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: reveal)
        }
        idleWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.goIdle() }
        idleWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.idleDelay, execute: work)
    }

    private func goIdle() {
        guard attached, window != nil, bounds.width > 1, bounds.height > 1 else { return }
        let token = activity
        arView.snapshot(saveToHDR: false) { [weak self] image in
            guard let self, let image, token == self.activity, self.attached else { return }
            self.still.image = image
            self.still.isHidden = false
            self.revealWork?.cancel()
            let wasFirstResponder = self.window?.firstResponder === self.arView
            self.arView.removeFromSuperview()
            self.attached = false
            if wasFirstResponder { self.window?.makeFirstResponder(self) }
        }
    }

    /// Con la vista fuera, los eventos llegan aquí: se vuelve a poner y se le pasan. Los que el visor no usa (un clic derecho, una
    /// tecla cualquiera) RealityKit los devuelve a quien está encima, que es este contenedor: reenviárselos otra vez era un bucle sin
    /// fin que agotaba la pila y cerraba la app. Si vuelve mientras se está reenviando, sigue hacia arriba por la cadena normal.
    private var forwarding = false
    private func forward(to viewer: () -> Void, orUp up: () -> Void) {
        guard !forwarding else { up(); return }
        forwarding = true
        defer { forwarding = false }
        activate()
        viewer()
    }

    override func mouseDown(with event: NSEvent) { forward(to: { arView.mouseDown(with: event) }, orUp: { super.mouseDown(with: event) }) }
    override func mouseDragged(with event: NSEvent) { forward(to: { arView.mouseDragged(with: event) }, orUp: { super.mouseDragged(with: event) }) }
    override func mouseUp(with event: NSEvent) { forward(to: { arView.mouseUp(with: event) }, orUp: { super.mouseUp(with: event) }) }
    override func rightMouseDown(with event: NSEvent) { forward(to: { arView.rightMouseDown(with: event) }, orUp: { super.rightMouseDown(with: event) }) }
    override func rightMouseDragged(with event: NSEvent) { forward(to: { arView.rightMouseDragged(with: event) }, orUp: { super.rightMouseDragged(with: event) }) }
    override func otherMouseDragged(with event: NSEvent) { forward(to: { arView.otherMouseDragged(with: event) }, orUp: { super.otherMouseDragged(with: event) }) }
    override func scrollWheel(with event: NSEvent) { forward(to: { arView.scrollWheel(with: event) }, orUp: { super.scrollWheel(with: event) }) }
    override func magnify(with event: NSEvent) { forward(to: { arView.magnify(with: event) }, orUp: { super.magnify(with: event) }) }
    /// Las teclas que el visor no usa ni siquiera despiertan la vista.
    override func keyDown(with event: NSEvent) {
        guard OrbitARView.handles(event), window?.firstResponder !== arView else {
            super.keyDown(with: event)
            return
        }
        forward(to: { arView.keyDown(with: event) }, orUp: { super.keyDown(with: event) })
    }
}

/// La foto fija no se queda con los clics: los recibe el contenedor.
final class PassThroughImageView: NSImageView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

struct ModelViewer: NSViewRepresentable {
    var model: LoadedModel?
    var entity: ModelEntity?
    var markers: [SIMD3<Float>]
    /// Capas superpuestas (cámaras, ARKit, volumen, cúpula); se sustituyen enteras.
    var overlay: Entity? = nil
    /// Cambia para pedir que la cámara vuelva a encuadrar la pieza.
    var reframeToken = 0
    /// Eje y encuadre del giro; `nil` mientras no se conoce la base (entonces, el centro de la malla y su Y).
    var orbit: OrbitFrame? = nil
    /// Malla contra la que se eligen los puntos si no es la entera: la que se ve (pieza aislada). Si no, un clic en el
    /// hueco donde estaba la mesa marcaba un punto en la mesa invisible.
    var pickRays: RayMesh? = nil
    var preset: OrbitARView.Preset? = nil
    var presetToken = 0
    var onPick: (SIMD3<Float>?) -> Void

    final class Coordinator {
        var shownEntity: ObjectIdentifier?
        var shownOverlay: ObjectIdentifier?
        var reframeToken = 0
        var presetToken = 0
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> ViewerContainer { ViewerContainer(frame: .zero) }

    static func dismantleNSView(_ container: ViewerContainer, coordinator: Coordinator) { container.stop() }

    func updateNSView(_ container: ViewerContainer, context: Context) {
        let view = container.arView
        view.onPick = onPick
        view.rays = pickRays ?? model?.rays
        if let model { view.setOrbit(orbit ?? OrbitFrame(center: model.center, radius: model.radius)) }
        if let entity, model != nil, context.coordinator.shownEntity != ObjectIdentifier(entity) {
            view.show(entity)
            context.coordinator.shownEntity = ObjectIdentifier(entity)
        }
        let overlayID = overlay.map(ObjectIdentifier.init)
        if overlayID != context.coordinator.shownOverlay {
            view.setOverlay(overlay)
            context.coordinator.shownOverlay = overlayID
        }
        if reframeToken != context.coordinator.reframeToken {
            context.coordinator.reframeToken = reframeToken
            view.reframe()
        }
        if presetToken != context.coordinator.presetToken {
            context.coordinator.presetToken = presetToken
            if let preset { view.show(preset) }
        }
        view.setMarkers(markers, radius: model?.radius ?? 0.05)
    }
}
