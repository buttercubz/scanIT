import CoreGraphics
import Foundation
import ImageIO
import ReconEngine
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
        var sceneOptions = SyntheticScene.Options()
        sceneOptions.radius = o.radius
        sceneOptions.withSheet = o.withSheet
        sceneOptions.printScale = o.printScale
        sceneOptions.verticalFOVDegrees = o.verticalFOVDegrees
        let scene = try SyntheticScene(options: sceneOptions)
        let mesh = scene.mesh

        var manifest = SessionManifest(name: "Sintética \(o.views) vistas\(o.withDepth ? " + LiDAR" : "")\(o.withSheet ? " + hoja" : "")",
                                       captureMode: .heif48, depthSource: o.withDepth ? .lidar : .none,
                                       depthStrategy: o.withDepth ? .perPhoto : nil, source: "synth")
        let folder = try SessionFolder.create(at: root, manifest: manifest)
        let intrinsics = scene.intrinsics(width: o.width, height: o.height)
        let f35 = scene.focalLength35mm(width: o.width, height: o.height)

        let elevations: [Float] = o.withSheet ? [22, 40, 58, 75] : [-30, 5, 35, 65]
        let perRing = max(1, o.views / elevations.count)
        let start = Date()
        var index = 0
        for (ringIndex, elevation) in elevations.enumerated() {
            for k in 0..<perRing {
                index += 1
                let azimuth = Float(k) / Float(perRing) * 2 * .pi + Float(ringIndex) * 0.2
                let cg = try scene.render(azimuth: azimuth, elevationDegrees: elevation, width: o.width, height: o.height)
                let framePath = "frames/\(SessionFolder.padded(index)).jpg"
                let frameURL = try folder.resolve(framePath)
                try writeJPEG(cg, to: frameURL, focal35: f35)

                var shot = ShotRecord(
                    index: index, frameFile: framePath, sha256: try FileHasher.sha256Hex(of: frameURL),
                    byteCount: Int64((try FileManager.default.attributesOfItem(atPath: frameURL.path)[.size] as? NSNumber)?.intValue ?? 0),
                    intrinsics: intrinsics, imageSize: .init(width: cg.width, height: cg.height),
                    ring: [.low, .mid, .mid, .high][ringIndex], yawDegrees: Double(azimuth * 180 / .pi),
                    pitchDegrees: Double(-elevation), capturedAt: start.addingTimeInterval(Double(index) * 2))

                if o.withDepth {
                    let pose = scene.pose(azimuth: azimuth, elevationDegrees: elevation)
                    let depth = scene.depth(pose: pose, width: o.depthWidth, height: o.depthHeight)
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
