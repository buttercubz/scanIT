import AppKit
import CoreGraphics
import Foundation
import ImageIO
import ReconEngine
import SceneKit
import ScanCore
import UniformTypeIdentifiers

/// `scanit synth`: genera una sesión sintética con verdad de terreno para probar el pipeline completo
/// sin iPhone: una "piedra" texturizada de tamaño conocido, fotografiada en anillos con SceneKit,
/// y opcionalmente profundidad tipo LiDAR exacta (rayos contra la malla real) con intrínsecos.
enum Synth {
    struct Options {
        var views = 72
        var width = 1600
        var height = 1200
        var radius: Float = 0.06 // 12 cm de diámetro nominal
        var withDepth = true
        var depthWidth = 256
        var depthHeight = 192
        var verticalFOVDegrees: Float = 45
        /// Pieza apoyada sobre la hoja de calibración (A4); cámaras solo por encima de la mesa.
        var withSheet = false
        /// Escala real de la impresora (horizontal, vertical) para simular una hoja mal impresa.
        var printScale: SIMD2<Double> = [1, 1]
    }

    struct Truth: Codable {
        var boundsMinMeters: [Float]
        var boundsMaxMeters: [Float]
        var sizeMillimeters: [Float]
        var views: Int
        var withDepth: Bool
        /// Con hoja: lo que mediría el calibre entre A–B y C–D, y la pieza en el sistema de la hoja (mm).
        var sheetMeasuredHorizontalMillimeters: Double?
        var sheetMeasuredVerticalMillimeters: Double?
        var sizeInSheetFrameMillimeters: [Float]?
    }

    static func run(into root: URL, options o: Options) throws {
        var rng = LCG(seed: 42)
        var mesh = rock(radius: o.withSheet ? 0.045 : o.radius)
        if o.withSheet {
            // Apoyada sobre la hoja (y = 0).
            let minY = mesh.bounds.min.y
            mesh.positions = mesh.positions.map { $0 - SIMD3(0, minY, 0) }
        }
        let texture = makeTexture(size: 2048, rng: &rng)

        // Escena SceneKit con material sin iluminación: color idéntico desde todas las vistas.
        let scene = SCNScene()
        scene.background.contents = NSColor(white: 0.5, alpha: 1)
        let geometry = scnGeometry(mesh)
        let material = SCNMaterial()
        material.diffuse.contents = texture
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
        let cameraNode = SCNNode()
        cameraNode.camera = camera
        scene.rootNode.addChildNode(cameraNode)

        guard let device = MTLCreateSystemDefaultDevice() else { throw ScanCoreError.metalUnavailable }
        let renderer = SCNRenderer(device: device, options: nil)
        renderer.scene = scene
        renderer.pointOfView = cameraNode

        var manifest = SessionManifest(name: "Sintética \(o.views) vistas\(o.withDepth ? " + LiDAR" : "")\(o.withSheet ? " + hoja" : "")",
                                       captureMode: .heif48, depthSource: o.withDepth ? .lidar : .none,
                                       depthStrategy: o.withDepth ? .perPhoto : nil, source: "synth")
        let folder = try SessionFolder.create(at: root, manifest: manifest)
        let rays = RayMesh(mesh: mesh)
        let fy = Double(o.height) / 2 / tan(Double(o.verticalFOVDegrees) * .pi / 360)
        let intrinsics = CameraIntrinsics(fx: fy, fy: fy, cx: Double(o.width) / 2, cy: Double(o.height) / 2,
                                          referenceSize: .init(width: o.width, height: o.height))
        let f35 = Int((fy * 43.27 / sqrt(Double(o.width * o.width + o.height * o.height))).rounded())

        let elevations: [Float] = o.withSheet ? [22, 40, 58, 75] : [-30, 5, 35, 65]
        let target = o.withSheet ? SIMD3<Float>(0, (mesh.bounds.max.y) * 0.35, 0) : .zero
        let perRing = max(1, o.views / elevations.count)
        let start = Date()
        var index = 0
        for (ringIndex, elevation) in elevations.enumerated() {
            for k in 0..<perRing {
                index += 1
                let azimuth = Float(k) / Float(perRing) * 2 * .pi + Float(ringIndex) * 0.2
                let distance = o.withSheet ? 0.33 : o.radius * 4.2
                let el = elevation * .pi / 180
                let eye = SIMD3<Float>(cos(el) * sin(azimuth), sin(el), cos(el) * cos(azimuth)) * distance
                cameraNode.simdPosition = eye + target
                cameraNode.simdLook(at: target, up: [0, 1, 0], localFront: [0, 0, -1])

                let image = renderer.snapshot(atTime: 0, with: CGSize(width: o.width, height: o.height), antialiasingMode: .multisampling4X)
                guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                    throw ScanCoreError.imageDecodingFailed("render \(index)")
                }
                let framePath = "frames/\(SessionFolder.padded(index)).jpg"
                try writeJPEG(cg, to: try folder.resolve(framePath), focal35: f35)
                let frameURL = try folder.resolve(framePath)

                var shot = ShotRecord(
                    index: index, frameFile: framePath, sha256: try FileHasher.sha256Hex(of: frameURL),
                    byteCount: Int64((try FileManager.default.attributesOfItem(atPath: frameURL.path)[.size] as? NSNumber)?.intValue ?? 0),
                    intrinsics: intrinsics, imageSize: .init(width: cg.width, height: cg.height),
                    ring: [.low, .mid, .mid, .high][ringIndex], yawDegrees: Double(azimuth * 180 / .pi),
                    pitchDegrees: Double(-elevation), capturedAt: start.addingTimeInterval(Double(index) * 2))

                if o.withDepth {
                    let pose = CameraPose(translation: cameraNode.simdWorldPosition, rotation: cameraNode.simdWorldOrientation)
                    let k = intrinsics.scaled(to: .init(width: o.depthWidth, height: o.depthHeight))
                    var depth = [Float](repeating: 0, count: o.depthWidth * o.depthHeight)
                    for v in 0..<o.depthHeight {
                        for u in 0..<o.depthWidth {
                            let dir = SIMD3<Float>(Float((Double(u) + 0.5 - k.cx) / k.fx), -Float((Double(v) + 0.5 - k.cy) / k.fy), -1)
                            if let hit = rays.intersect(origin: pose.translation, direction: pose.quaternion.act(dir)) {
                                depth[v * o.depthWidth + u] = hit.distance
                            }
                        }
                    }
                    let depthPath = SessionFolder.depthFileName(index: index)
                    try AuxiliaryImageIO.writeDepthTIFF(values: depth, width: o.depthWidth, height: o.depthHeight, to: try folder.resolve(depthPath))
                    shot.depthFile = depthPath
                    shot.depthSHA256 = try FileHasher.sha256Hex(of: try folder.resolve(depthPath))
                }
                manifest.shots.append(shot)
            }
        }
        try folder.writeManifest(manifest)

        // Verdad de terreno fuera del contrato (solo para validar).
        let b = mesh.bounds
        let truthDir = root.appending(path: "truth", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: truthDir, withIntermediateDirectories: true)
        let size = (b.max - b.min) * 1000
        let truth = Truth(boundsMinMeters: [b.min.x, b.min.y, b.min.z], boundsMaxMeters: [b.max.x, b.max.y, b.max.z],
                          sizeMillimeters: [size.x, size.y, size.z], views: index, withDepth: o.withDepth,
                          sheetMeasuredHorizontalMillimeters: o.withSheet ? CalibrationSheet.nominalCheckDistance * o.printScale.x : nil,
                          sheetMeasuredVerticalMillimeters: o.withSheet ? CalibrationSheet.nominalCheckDistance * o.printScale.y : nil,
                          // Sistema de la hoja: x = x, y = −z, z = y (altura sobre la hoja).
                          sizeInSheetFrameMillimeters: o.withSheet ? [size.x, size.z, size.y] : nil)
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        try e.encode(truth).write(to: truthDir.appending(path: "truth.json"))
        try STLWriter.writeBinary(mesh: mesh, to: truthDir.appending(path: "truth_mm.stl"), options: .millimeters(calibrationFactor: 1))
    }

    // MARK: - Objeto

    /// Esfera deformada (tipo canto rodado) con UV esféricas; radio nominal `radius`.
    static func rock(radius: Float, segments: Int = 160, rings: Int = 80) -> TriangleMesh {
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

    static func scnGeometry(_ mesh: TriangleMesh) -> SCNGeometry {
        let segments = 160, rings = 80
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
            ctx.fillEllipse(in: CGRect(x: CGFloat(rng.next(in: 0...Double(size))), y: CGFloat(rng.next(in: 0...Double(size))), width: r, height: r * CGFloat(rng.next(in: 0.5...1.5))))
        }
        for _ in 0..<1500 {
            ctx.setStrokeColor(CGColor(gray: CGFloat(rng.unit()), alpha: 0.8))
            ctx.setLineWidth(CGFloat(rng.next(in: 1...4)))
            let x = CGFloat(rng.next(in: 0...Double(size))), y = CGFloat(rng.next(in: 0...Double(size)))
            ctx.strokeLineSegments(between: [CGPoint(x: x, y: y), CGPoint(x: x + CGFloat(rng.next(in: -40...40)), y: y + CGFloat(rng.next(in: -40...40)))])
        }
        return ctx.makeImage()!
    }

    static func writeJPEG(_ image: CGImage, to url: URL, focal35: Int) throws {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw ScanCoreError.imageDecodingFailed(url.lastPathComponent)
        }
        CGImageDestinationAddImage(dest, image, [
            kCGImageDestinationLossyCompressionQuality: 0.95,
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifFocalLenIn35mmFilm: focal35],
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "scanIT", kCGImagePropertyTIFFModel: "Synth"],
        ] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw ScanCoreError.imageDecodingFailed(url.lastPathComponent) }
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
