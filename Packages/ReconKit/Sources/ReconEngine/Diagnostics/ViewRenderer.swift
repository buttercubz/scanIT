import AppKit
import CoreText
import Foundation
import ImageIO
import SceneKit
import ScanCore
import simd
import UniformTypeIdentifiers

/// Vistas de la pieza para el diagnóstico y para el asistente, en el sistema de impresión (mm, Z arriba).
public enum ViewRenderer {
    public enum View: String, Codable, Sendable, CaseIterable {
        case iso, top, bottom, front, back, left, right

        /// Dirección desde la pieza hacia la cámara.
        var direction: SIMD3<Double> {
            switch self {
            case .iso: simd_normalize(SIMD3(1, -1.2, 0.9))
            case .top: [0, 0, 1]
            case .bottom: [0, 0, -1]
            case .front: [0, -1, 0]
            case .back: [0, 1, 0]
            case .left: [-1, 0, 0]
            case .right: [1, 0, 0]
            }
        }

        public var displayName: String {
            switch self {
            case .iso: "isométrica"
            case .top: "arriba (+Z)"
            case .bottom: "base (−Z)"
            case .front: "frente (−Y)"
            case .back: "detrás (+Y)"
            case .left: "izquierda (−X)"
            case .right: "derecha (+X)"
            }
        }
    }

    /// Acercar la cámara a una zona (mm, sistema de la malla); `direction`: desde dónde se mira (si no, la vista).
    public struct Focus: Sendable {
        public var center: SIMD3<Double>
        public var radius: Double
        public var direction: SIMD3<Double>?

        public init(center: SIMD3<Double>, radius: Double, direction: SIMD3<Double>? = nil) {
            self.center = center
            self.radius = radius
            self.direction = direction
        }
    }

    public enum Mode: String, Codable, Sendable, CaseIterable {
        /// Color real de la reconstrucción.
        case texture
        /// Gris con luces: forma y defectos de superficie.
        case shaded
        /// Rojo = 0 cámaras, naranja = 1–2, verde = 3 o más.
        case coverage
        /// Caras planas en azules, cilindros en violeta, con sus IDs.
        case features
        /// Desviación de la superficie (`Scene.vertexDeviation`): rojo = bulto, azul = hoyo, gris = bien.
        case deviation
        /// Espesor de pared (`Scene.vertexThickness`): rojo por debajo del mínimo imprimible, naranja hasta el doble.
        case thickness
        /// Fidelidad a las fotos (`Scene.vertexOutside`): magenta donde la malla se sale de la silueta real de la pieza.
        case fidelity
    }

    /// Marca con texto en un punto de la escena (huecos, paredes finas, defectos…).
    public struct Marker: Sendable {
        public var label: String
        public var position: SIMD3<Double>
        public init(label: String, position: SIMD3<Double>) {
            self.label = label
            self.position = position
        }
    }

    public struct Scene: @unchecked Sendable {
        /// Malla en el sistema de la pieza (mm).
        public var mesh: TriangleMesh
        /// Para el modo textura: OBJ original (UV y materiales) y la transformación a la pieza.
        public var textured: OBJModel?
        public var frame: PartFrame?
        public var triangleViews: [UInt8]?
        public var featureLabels: [Int32]?
        public var features: MeshFeatures?
        /// Desviación de cada vértice (mm, + hacia fuera), para el modo `deviation`.
        public var vertexDeviation: [Double]?
        /// Espesor de pared en cada vértice (mm; `nil` o ∞ si no se pudo medir) y el mínimo imprimible, para `thickness`.
        public var vertexThickness: [Double]?
        public var thicknessLimit: Double = 0.8
        /// Fracción de las fotos (0–1) en que cada vértice cae fuera de la silueta real de la pieza, para `fidelity`.
        public var vertexOutside: [Double]?
        public var markers: [Marker] = []

        public init(mesh: TriangleMesh, textured: OBJModel? = nil, frame: PartFrame? = nil, triangleViews: [UInt8]? = nil,
                    featureLabels: [Int32]? = nil, features: MeshFeatures? = nil) {
            self.mesh = mesh
            self.textured = textured
            self.frame = frame
            self.triangleViews = triangleViews
            self.featureLabels = featureLabels
            self.features = features
        }
    }

    public static func render(_ scene: Scene, view: View, mode requested: Mode, size: CGSize = CGSize(width: 1280, height: 960),
                              focus: Focus? = nil) throws -> CGImage {
        // Sin textura difusa (p. ej. detalle `custom` sin ese mapa) el modo textura sería una silueta plana: se sombrea.
        let hasTexture = scene.textured.map { !$0.uvs.isEmpty && $0.materials.contains { $0.diffuseTexture != nil } } ?? false
        let mode: Mode = requested == .texture && !(hasTexture && scene.frame != nil) ? .shaded : requested
        let scn = SCNScene()
        scn.background.contents = NSColor(white: 0.93, alpha: 1)
        let node = try geometryNode(scene, mode: mode)
        scn.rootNode.addChildNode(node)

        let b = scene.mesh.bounds
        let lo = SIMD3<Double>(b.min), hi = SIMD3<Double>(b.max)
        let whole = max(simd_length(hi - lo) / 2, 1)
        let center = focus?.center ?? (lo + hi) / 2
        let radius = focus.map { max($0.radius, 0.5) } ?? whole
        let direction = focus?.direction.flatMap { simd_length($0) > 1e-9 ? simd_normalize($0) : nil } ?? view.direction
        let camera = SCNCamera()
        camera.usesOrthographicProjection = true
        camera.orthographicScale = radius * 1.1
        camera.zNear = 0.1
        // De cerca, la cámara sigue fuera de la pieza: el plano lejano llega a toda ella.
        camera.zFar = (whole + radius) * 20
        let cameraNode = SCNNode()
        cameraNode.camera = camera
        let eye = center + direction * (focus == nil ? radius * 6 : whole * 3 + radius)
        cameraNode.simdPosition = SIMD3<Float>(eye)
        // Orientación construida a mano: `simdLook` devuelve un cuaternión nulo cuando la cámara mira justo
        // en sentido contrario a su eje frontal (vista desde abajo) y la imagen sale vacía.
        let up: SIMD3<Double> = abs(direction.z) > 0.9 ? [0, 1, 0] : [0, 0, 1]
        let forward = simd_normalize(center - eye)
        let right = simd_normalize(simd_cross(forward, up))
        let cameraUp = simd_cross(right, forward)
        cameraNode.simdOrientation = simd_quatf(simd_float3x3(columns: (SIMD3<Float>(right), SIMD3<Float>(cameraUp), SIMD3<Float>(-forward))))
        scn.rootNode.addChildNode(cameraNode)

        if mode != .texture {
            let ambient = SCNNode()
            ambient.light = SCNLight()
            ambient.light!.type = .ambient
            ambient.light!.intensity = 450
            scn.rootNode.addChildNode(ambient)
            // Luz principal desde la cámara (misma orientación, construida a mano como la de la cámara): todas las
            // vistas quedan iluminadas igual, también la de abajo, y los colores de la leyenda son comparables.
            // Ambiente + principal no pasa de 1000 para no quemar las caras que miran a la cámara.
            let key = SCNNode()
            key.light = SCNLight()
            key.light!.type = .directional
            key.light!.intensity = 550
            key.simdPosition = SIMD3<Float>(eye)
            key.simdOrientation = cameraNode.simdOrientation
            scn.rootNode.addChildNode(key)
        }

        guard let device = MTLCreateSystemDefaultDevice() else { throw ScanCoreError.metalUnavailable }
        let renderer = SCNRenderer(device: device, options: nil)
        renderer.scene = scn
        renderer.pointOfView = cameraNode
        let image = renderer.snapshot(atTime: 0, with: size, antialiasingMode: .multisampling4X)
        guard var cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            throw ScanCoreError.imageDecodingFailed("render \(view.rawValue)")
        }
        if mode == .features, let features = scene.features {
            cg = label(cg, features: features, view: view, renderer: renderer, size: size) ?? cg
        }
        if !scene.markers.isEmpty {
            cg = mark(cg, markers: scene.markers, renderer: renderer, size: size) ?? cg
        }
        return cg
    }

    public static func writePNG(_ image: CGImage, to url: URL) throws {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw ScanCoreError.imageDecodingFailed(url.lastPathComponent)
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { throw ScanCoreError.imageDecodingFailed(url.lastPathComponent) }
    }

    // MARK: - Geometría

    private static func geometryNode(_ scene: Scene, mode: Mode) throws -> SCNNode {
        if mode == .texture, let obj = scene.textured, let frame = scene.frame, !obj.uvs.isEmpty {
            return texturedNode(obj, frame: frame)
        }
        // Triángulos sin compartir vértices: color y normal planos por triángulo.
        let m = scene.mesh
        var vertices: [SCNVector3] = [], normals: [SCNVector3] = [], colors: [SIMD4<Float>] = []
        vertices.reserveCapacity(m.indices.count)
        let planeCount = scene.features?.planes.count ?? 0
        for t in 0..<m.triangleCount {
            let (a, b, c) = m.triangle(t)
            let nrm = simd_normalize(simd_cross(b - a, c - a))
            let color: SIMD4<Float>
            switch mode {
            case .coverage:
                let v = scene.triangleViews.map { $0[t] } ?? 0
                color = v == 0 ? [0.86, 0.16, 0.12, 1] : v <= 2 ? [0.98, 0.6, 0.12, 1] : [0.2, 0.7, 0.3, 1]
            case .deviation:
                // Media de sus vértices: ±0,1 mm gris; hasta ±1 mm, de gris a rojo (bulto) o azul (hoyo).
                let d = scene.vertexDeviation.map { dev -> Double in
                    let i = (3 * t..<3 * t + 3).map { Int(m.indices[$0]) }.filter { $0 < dev.count }
                    return i.isEmpty ? 0 : i.map { dev[$0] }.reduce(0, +) / Double(i.count)
                } ?? 0
                let k = Float(min(1, max(0, (abs(d) - 0.1) / 0.9)))
                color = d > 0 ? [0.78 + 0.2 * k, 0.78 - 0.6 * k, 0.78 - 0.65 * k, 1] : [0.78 - 0.65 * k, 0.78 - 0.4 * k, 0.78 + 0.2 * k, 1]
            case .thickness:
                // La pared más fina de sus vértices.
                let d = scene.vertexThickness.map { th -> Double in
                    (3 * t..<3 * t + 3).map { Int(m.indices[$0]) }.filter { $0 < th.count }.map { th[$0] }.min() ?? .infinity
                } ?? .infinity
                let limit = scene.thicknessLimit
                color = d < limit ? [0.88, 0.15, 0.12, 1] : d < 2 * limit ? [0.98, 0.6, 0.12, 1]
                    : d < 4 * limit ? [0.95, 0.88, 0.45, 1] : [0.75, 0.75, 0.75, 1]
            case .fidelity:
                let f = scene.vertexOutside.map { out -> Double in
                    let i = (3 * t..<3 * t + 3).map { Int(m.indices[$0]) }.filter { $0 < out.count }
                    return i.isEmpty ? 0 : i.map { out[$0] }.reduce(0, +) / Double(i.count)
                } ?? 0
                let k = Float(min(1, max(0, (f - 0.12) / 0.45)))
                color = [0.76 + 0.2 * k, 0.76 - 0.6 * k, 0.76 + 0.1 * k, 1]
            case .features:
                let l = scene.featureLabels.map { Int($0[t]) } ?? -1
                if l < 0 {
                    color = [0.78, 0.78, 0.78, 1]
                } else if l < planeCount {
                    let k = Float(l % 6) / 6
                    color = [0.15 + 0.25 * k, 0.45 + 0.3 * k, 0.95 - 0.2 * k, 1]
                } else {
                    color = [0.62, 0.25, 0.85, 1]
                }
            default:
                color = [0.75, 0.75, 0.75, 1]
            }
            for v in [a, b, c] {
                vertices.append(SCNVector3(v.x, v.y, v.z))
                normals.append(SCNVector3(nrm.x, nrm.y, nrm.z))
                colors.append(color)
            }
        }
        let colorData = colors.withUnsafeBufferPointer { Data(buffer: $0) }
        let colorSource = SCNGeometrySource(data: colorData, semantic: .color, vectorCount: colors.count,
                                            usesFloatComponents: true, componentsPerVector: 4,
                                            bytesPerComponent: MemoryLayout<Float>.size, dataOffset: 0,
                                            dataStride: MemoryLayout<SIMD4<Float>>.stride)
        let element = SCNGeometryElement(indices: (0..<UInt32(vertices.count)).map { $0 }, primitiveType: .triangles)
        let geometry = SCNGeometry(sources: [SCNGeometrySource(vertices: vertices), SCNGeometrySource(normals: normals), colorSource],
                                   elements: [element])
        let material = SCNMaterial()
        material.lightingModel = .lambert
        material.diffuse.contents = NSColor.white
        material.isDoubleSided = true
        geometry.materials = [material]
        return SCNNode(geometry: geometry)
    }

    private static func texturedNode(_ obj: OBJModel, frame: PartFrame) -> SCNNode {
        let m = obj.mesh
        var byMaterial: [Int: (vertices: [SCNVector3], uvs: [CGPoint])] = [:]
        for t in 0..<m.triangleCount {
            let material = t < obj.triangleMaterials.count ? Int(obj.triangleMaterials[t]) : 0
            for k in 0..<3 {
                let corner = 3 * t + k
                let p = frame.apply(m.positions[Int(m.indices[corner])])
                let uvIndex = corner < obj.cornerUVIndices.count ? obj.cornerUVIndices[corner] : .max
                let uv = uvIndex == .max ? SIMD2<Float>(0, 0) : obj.uvs[Int(uvIndex)]
                byMaterial[material, default: ([], [])].vertices.append(SCNVector3(p.x, p.y, p.z))
                // SceneKit tiene el origen de las UV arriba; OBJ abajo.
                byMaterial[material, default: ([], [])].uvs.append(CGPoint(x: Double(uv.x), y: 1 - Double(uv.y)))
            }
        }
        let parent = SCNNode()
        for (materialIndex, data) in byMaterial.sorted(by: { $0.key < $1.key }) {
            let element = SCNGeometryElement(indices: (0..<UInt32(data.vertices.count)).map { $0 }, primitiveType: .triangles)
            let geometry = SCNGeometry(sources: [SCNGeometrySource(vertices: data.vertices), SCNGeometrySource(textureCoordinates: data.uvs)],
                                       elements: [element])
            let material = SCNMaterial()
            material.lightingModel = .constant
            material.isDoubleSided = true
            if materialIndex < obj.materials.count, let url = obj.materials[materialIndex].diffuseTexture,
               let image = NSImage(contentsOf: url) {
                material.diffuse.contents = image
            } else {
                material.diffuse.contents = NSColor(white: 0.7, alpha: 1)
            }
            geometry.materials = [material]
            parent.addChildNode(SCNNode(geometry: geometry))
        }
        return parent
    }

    // MARK: - Rótulos

    /// Escribe los IDs de los rasgos visibles sobre la imagen.
    /// Un punto rojo y su etiqueta en cada marca (se dibujan encima: también las que tapa la pieza).
    private static func mark(_ image: CGImage, markers: [Marker], renderer: SCNRenderer, size: CGSize) -> CGImage? {
        let w = image.width, h = image.height
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let sx = CGFloat(w) / size.width, sy = CGFloat(h) / size.height
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 20 * sx, nil)
        for marker in markers {
            let p = renderer.projectPoint(SCNVector3(marker.position.x, marker.position.y, marker.position.z))
            let x = CGFloat(p.x) * sx, y = CGFloat(p.y) * sy
            guard x > 0, y > 0, x < CGFloat(w), y < CGFloat(h) else { continue }
            ctx.setFillColor(CGColor(red: 0.9, green: 0.1, blue: 0.1, alpha: 1))
            ctx.fillEllipse(in: CGRect(x: x - 6 * sx, y: y - 6 * sy, width: 12 * sx, height: 12 * sy))
            let attributed = NSAttributedString(string: marker.label, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red: 0.6, green: 0, blue: 0, alpha: 1),
            ])
            let line = CTLineCreateWithAttributedString(attributed)
            let tw = CTLineGetTypographicBounds(line, nil, nil, nil)
            ctx.setFillColor(CGColor(gray: 1, alpha: 0.85))
            ctx.fill(CGRect(x: x + 8 * sx, y: y - 4 * sy, width: tw + 8, height: 26 * sy))
            ctx.textPosition = CGPoint(x: x + 12 * sx, y: y + 2 * sy)
            CTLineDraw(line, ctx)
        }
        return ctx.makeImage()
    }

    private static func label(_ image: CGImage, features: MeshFeatures, view: View, renderer: SCNRenderer, size: CGSize) -> CGImage? {
        let w = image.width, h = image.height
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let sx = CGFloat(w) / size.width, sy = CGFloat(h) / size.height
        var items: [(String, SIMD3<Double>)] = []
        for p in features.planes where simd_dot(p.normal.simd, view.direction) > 0.2 { items.append((p.id, p.centroid.simd)) }
        for c in features.cylinders {
            items.append(("\(c.id) Ø\(String(format: "%.2f", c.diameter))", c.center.simd))
        }
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 22 * sx, nil)
        for (text, point) in items {
            let projected = renderer.projectPoint(SCNVector3(point.x, point.y, point.z))
            // projectPoint devuelve coordenadas de vista con origen abajo a la izquierda, como CGContext.
            let x = CGFloat(projected.x) * sx, y = CGFloat(projected.y) * sy
            guard x > 0, y > 0, x < CGFloat(w), y < CGFloat(h) else { continue }
            let attributed = NSAttributedString(string: text, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1),
            ])
            let line = CTLineCreateWithAttributedString(attributed)
            let tw = CTLineGetTypographicBounds(line, nil, nil, nil)
            ctx.setFillColor(CGColor(gray: 1, alpha: 0.85))
            ctx.fill(CGRect(x: x - 4, y: y - 6 * sy, width: tw + 8, height: 30 * sy))
            ctx.textPosition = CGPoint(x: x, y: y)
            CTLineDraw(line, ctx)
        }
        return ctx.makeImage()
    }
}
