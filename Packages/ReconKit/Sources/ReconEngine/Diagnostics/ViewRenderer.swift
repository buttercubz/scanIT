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

    public enum Mode: String, Codable, Sendable, CaseIterable {
        /// Color real de la reconstrucción.
        case texture
        /// Gris con luces: forma y defectos de superficie.
        case shaded
        /// Rojo = 0 cámaras, naranja = 1–2, verde = 3 o más.
        case coverage
        /// Caras planas en azules, cilindros en violeta, con sus IDs.
        case features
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

    public static func render(_ scene: Scene, view: View, mode requested: Mode, size: CGSize = CGSize(width: 1280, height: 960)) throws -> CGImage {
        // Sin textura difusa (p. ej. detalle `custom` sin ese mapa) el modo textura sería una silueta plana: se sombrea.
        let hasTexture = scene.textured.map { !$0.uvs.isEmpty && $0.materials.contains { $0.diffuseTexture != nil } } ?? false
        let mode: Mode = requested == .texture && !(hasTexture && scene.frame != nil) ? .shaded : requested
        let scn = SCNScene()
        scn.background.contents = NSColor(white: 0.93, alpha: 1)
        let node = try geometryNode(scene, mode: mode)
        scn.rootNode.addChildNode(node)

        let b = scene.mesh.bounds
        let lo = SIMD3<Double>(b.min), hi = SIMD3<Double>(b.max)
        let center = (lo + hi) / 2
        let radius = max(simd_length(hi - lo) / 2, 1)
        let camera = SCNCamera()
        camera.usesOrthographicProjection = true
        camera.orthographicScale = radius * 1.1
        camera.zNear = 0.1
        camera.zFar = radius * 20
        let cameraNode = SCNNode()
        cameraNode.camera = camera
        let eye = center + view.direction * radius * 6
        cameraNode.simdPosition = SIMD3<Float>(eye)
        // Orientación construida a mano: `simdLook` devuelve un cuaternión nulo cuando la cámara mira justo
        // en sentido contrario a su eje frontal (vista desde abajo) y la imagen sale vacía.
        let up: SIMD3<Double> = (view == .top || view == .bottom) ? [0, 1, 0] : [0, 0, 1]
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
