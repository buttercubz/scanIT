#if canImport(SceneKit)
import CoreGraphics
import Foundation
import Metal
import SceneKit
import simd
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Escena sintética con verdad de terreno: una "piedra" texturizada de tamaño conocido, opcionalmente apoyada
/// sobre la hoja de calibración. La usan `scanit synth` (sesiones de prueba en el Mac) y la cámara simulada de
/// CaptureApp en el simulador de iOS, donde no hay cámara real.
public final class SyntheticScene: @unchecked Sendable {
    public struct Options: Sendable {
        /// Radio nominal de la piedra en metros.
        public var radius: Float = 0.06
        /// Pieza apoyada sobre la hoja de calibración A4 (plano y = 0).
        public var withSheet = false
        /// Escala real de la impresora (horizontal, vertical) para simular una hoja mal impresa.
        public var printScale: SIMD2<Double> = [1, 1]
        public var verticalFOVDegrees: Float = 45

        public init() {}
    }

    public let options: Options
    /// Malla real de la pieza en metros (Y arriba), en el mismo sistema que las poses.
    public let mesh: TriangleMesh
    /// Punto al que miran las cámaras en órbita.
    public let target: SIMD3<Float>
    /// Distancia por defecto de la órbita.
    public let orbitDistance: Float

    private let renderer: SCNRenderer
    private let cameraNode = SCNNode()
    private let lock = NSLock()
    private let rays: RayMesh

    public init(options o: Options = Options()) throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw ScanCoreError.metalUnavailable }
        options = o
        var rng = LCG(seed: 42)
        var mesh = Self.rock(radius: o.withSheet ? 0.045 : o.radius)
        if o.withSheet {
            let minY = mesh.bounds.min.y
            mesh.positions = mesh.positions.map { $0 - SIMD3(0, minY, 0) }
        }
        self.mesh = mesh
        rays = RayMesh(mesh: mesh)
        target = o.withSheet ? SIMD3<Float>(0, mesh.bounds.max.y * 0.35, 0) : .zero
        orbitDistance = o.withSheet ? 0.33 : o.radius * 4.2

        // Material sin iluminación: color idéntico desde todas las vistas.
        let scene = SCNScene()
        scene.background.contents = CGColor(gray: 0.5, alpha: 1)
        let geometry = Self.scnGeometry(mesh)
        let material = SCNMaterial()
        material.diffuse.contents = Self.makeTexture(size: 2048, rng: &rng)
        material.lightingModel = .constant
        material.isDoubleSided = true
        geometry.materials = [material]
        scene.rootNode.addChildNode(SCNNode(geometry: geometry))
        if o.withSheet {
            let paper = CalibrationSheet.Paper.a4.sizeMillimeters
            let plane = SCNPlane(width: paper.width * o.printScale.x / 1000, height: paper.height * o.printScale.y / 1000)
            let sheetMaterial = SCNMaterial()
            sheetMaterial.diffuse.contents = CalibrationSheet.renderImage(paper: .a4, pixelsPerMM: 10)
            sheetMaterial.lightingModel = .constant
            sheetMaterial.isDoubleSided = true
            plane.materials = [sheetMaterial]
            let sheetNode = SCNNode(geometry: plane)
            sheetNode.eulerAngles.x = -.pi / 2 // hoja: x → x, y (arriba de la página) → −z, normal → +y
            sheetNode.simdPosition = [0, -0.0002, 0]
            scene.rootNode.addChildNode(sheetNode)
        }
        let camera = SCNCamera()
        camera.fieldOfView = CGFloat(o.verticalFOVDegrees)
        camera.projectionDirection = .vertical
        camera.zNear = 0.01
        camera.zFar = 10
        cameraNode.camera = camera
        scene.rootNode.addChildNode(cameraNode)

        renderer = SCNRenderer(device: device, options: nil)
        renderer.scene = scene
        renderer.pointOfView = cameraNode
    }

    // MARK: - Cámara

    /// Pose (cámara → mundo, convención OpenGL) de una cámara en órbita mirando al objetivo.
    /// `azimuth` en radianes; elevación en grados sobre el plano horizontal.
    public func pose(azimuth: Float, elevationDegrees: Float, distance: Float? = nil) -> CameraPose {
        lock.lock()
        defer { lock.unlock() }
        place(azimuth: azimuth, elevationDegrees: elevationDegrees, distance: distance)
        return CameraPose(translation: cameraNode.simdWorldPosition, rotation: cameraNode.simdWorldOrientation)
    }

    public func render(azimuth: Float, elevationDegrees: Float, distance: Float? = nil, width: Int, height: Int,
                       antialiased: Bool = true) throws -> CGImage {
        lock.lock()
        defer { lock.unlock() }
        place(azimuth: azimuth, elevationDegrees: elevationDegrees, distance: distance)
        let image = renderer.snapshot(atTime: 0, with: CGSize(width: width, height: height),
                                      antialiasingMode: antialiased ? .multisampling4X : .none)
        #if canImport(UIKit)
        let cg = image.cgImage
        #else
        let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        #endif
        guard let cg else { throw ScanCoreError.imageDecodingFailed("render sintético") }
        return cg
    }

    private func place(azimuth: Float, elevationDegrees: Float, distance: Float?) {
        let el = elevationDegrees * .pi / 180
        // Cerca del cenit se inclina un poco: `simdLook` no define la orientación mirando justo en vertical.
        let clamped = max(-89 * Float.pi / 180, min(89 * Float.pi / 180, el))
        let eye = SIMD3<Float>(cos(clamped) * sin(azimuth), sin(clamped), cos(clamped) * cos(azimuth)) * (distance ?? orbitDistance)
        cameraNode.simdPosition = eye + target
        cameraNode.simdLook(at: target, up: [0, 1, 0], localFront: [0, 0, -1])
    }

    public func intrinsics(width: Int, height: Int) -> CameraIntrinsics {
        let fy = Double(height) / 2 / tan(Double(options.verticalFOVDegrees) * .pi / 360)
        return CameraIntrinsics(fx: fy, fy: fy, cx: Double(width) / 2, cy: Double(height) / 2,
                                referenceSize: .init(width: width, height: height))
    }

    public func focalLength35mm(width: Int, height: Int) -> Int {
        let fy = intrinsics(width: width, height: height).fy
        return Int((fy * 43.27 / Double(width * width + height * height).squareRoot()).rounded())
    }

    /// Marcadores de la hoja que se verían enteros desde `pose`: dentro del encuadre, de frente y sin la pieza delante.
    /// Sustituye al lector de códigos de Vision donde no hay red neuronal (simulador).
    public func visibleSheetMarkers(pose: CameraPose, width: Int, height: Int) -> Set<Int> {
        guard options.withSheet else { return [] }
        let k = intrinsics(width: width, height: height)
        let inverse = pose.quaternion.inverse
        var visible = Set<Int>()
        for marker in CalibrationSheet.markers {
            // Hoja en el plano y = 0: x → x, arriba de la página → −z.
            let world = SIMD3<Float>(Float(marker.center.x / 1000), 0, Float(-marker.center.y / 1000))
            let local = inverse.act(world - pose.translation)
            guard local.z < -0.02 else { continue }
            let u = k.cx + k.fx * Double(local.x / -local.z), v = k.cy - k.fy * Double(local.y / -local.z)
            // Como el lector real: el código entero con margen y al menos ~120 px de lado (de más lejos o muy oblicuo no lo lee).
            let half = k.fx * 0.011 / Double(-local.z), margin = half * 1.5
            guard half > 60, u - margin > 0, u + margin < Double(width), v - margin > 0, v + margin < Double(height) else { continue }
            let toMarker = world - pose.translation, distance = simd_length(toMarker)
            if let hit = rays.intersect(origin: pose.translation, direction: toMarker / distance), hit.distance < distance - 0.002 { continue }
            visible.insert(marker.id)
        }
        return visible
    }

    /// Profundidad tipo LiDAR exacta (metros a lo largo del rayo… distancia euclídea al impacto; 0 = sin impacto).
    public func depth(pose: CameraPose, width: Int, height: Int) -> [Float] {
        let k = intrinsics(width: width, height: height)
        var depth = [Float](repeating: 0, count: width * height)
        let q = pose.quaternion
        for v in 0..<height {
            for u in 0..<width {
                let dir = SIMD3<Float>(Float((Double(u) + 0.5 - k.cx) / k.fx), -Float((Double(v) + 0.5 - k.cy) / k.fy), -1)
                if let hit = rays.intersect(origin: pose.translation, direction: q.act(dir)) {
                    depth[v * width + u] = hit.distance
                }
            }
        }
        return depth
    }

    // MARK: - Objeto

    /// Esfera deformada (tipo canto rodado) con UV esféricas; radio nominal `radius`.
    public static func rock(radius: Float, segments: Int = 160, rings: Int = 80) -> TriangleMesh {
        var positions: [SIMD3<Float>] = []
        var indices: [UInt32] = []
        for r in 0...rings {
            let phi = Float.pi * Float(r) / Float(rings)
            for s in 0...segments {
                let theta = 2 * Float.pi * Float(s) / Float(segments)
                let n = SIMD3(sin(phi) * cos(theta), cos(phi), sin(phi) * sin(theta))
                let bump = 1 + 0.18 * sin(3 * theta) * sin(2 * phi) + 0.07 * sin(5 * phi + 1) + 0.05 * cos(4 * theta + 2 * phi)
                positions.append(n * radius * SIMD3(1.15, 0.8, 1) * bump)
            }
        }
        let stride = UInt32(segments + 1)
        for r in 0..<UInt32(rings) {
            for s in 0..<UInt32(segments) {
                let a = r * stride + s, b = a + stride
                indices += [a, a + 1, b, a + 1, b + 1, b]
            }
        }
        return TriangleMesh(positions: positions, indices: indices)
    }

    static func scnGeometry(_ mesh: TriangleMesh, segments: Int = 160, rings: Int = 80) -> SCNGeometry {
        var uvs: [CGPoint] = []
        for r in 0...rings {
            for s in 0...segments { uvs.append(CGPoint(x: Double(s) / Double(segments), y: Double(r) / Double(rings))) }
        }
        let vertices = SCNGeometrySource(vertices: mesh.positions.map { SCNVector3($0.x, $0.y, $0.z) })
        let texcoords = SCNGeometrySource(textureCoordinates: uvs)
        let element = SCNGeometryElement(indices: mesh.indices, primitiveType: .triangles)
        return SCNGeometry(sources: [vertices, texcoords], elements: [element])
    }

    /// Textura con muchos rasgos distintos (círculos de colores sobre ruido): lo que necesita la fotogrametría.
    static func makeTexture(size: Int, rng: inout LCG) -> CGImage {
        let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(CGColor(red: 0.55, green: 0.5, blue: 0.42, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))
        for _ in 0..<6000 {
            let r = CGFloat(rng.next(in: 3...28))
            ctx.setFillColor(CGColor(red: CGFloat(rng.unit()), green: CGFloat(rng.unit()), blue: CGFloat(rng.unit()), alpha: 0.9))
            ctx.fillEllipse(in: CGRect(x: CGFloat(rng.next(in: 0...Double(size))), y: CGFloat(rng.next(in: 0...Double(size))),
                                       width: r, height: r * CGFloat(rng.next(in: 0.5...1.5))))
        }
        for _ in 0..<1500 {
            ctx.setStrokeColor(CGColor(gray: CGFloat(rng.unit()), alpha: 0.8))
            ctx.setLineWidth(CGFloat(rng.next(in: 1...4)))
            let x = CGFloat(rng.next(in: 0...Double(size))), y = CGFloat(rng.next(in: 0...Double(size)))
            ctx.strokeLineSegments(between: [CGPoint(x: x, y: y),
                                             CGPoint(x: x + CGFloat(rng.next(in: -40...40)), y: y + CGFloat(rng.next(in: -40...40)))])
        }
        return ctx.makeImage()!
    }
}

/// Generador congruencial reproducible (misma escena en cada ejecución).
struct LCG {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func unit() -> Double {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Double(state >> 11) / Double(1 << 53)
    }
    mutating func next(in range: ClosedRange<Double>) -> Double { range.lowerBound + unit() * (range.upperBound - range.lowerBound) }
}
#endif
