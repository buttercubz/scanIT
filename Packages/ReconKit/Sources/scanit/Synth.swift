import CoreGraphics
import Foundation
import ImageIO
import ReconEngine
import ScanCore
import simd
import UniformTypeIdentifiers

/// `scanit synth`: generates a synthetic session with ground truth to test the complete pipeline without an iPhone: a
/// textured part of known size (the "stone" or, with `--part bracket`, a mechanical bracket with a hole and a boss),
/// photographed in rings with SceneKit, and optionally exact LiDAR-like depth (rays against the real mesh) with intrinsics.
enum Synth {
    struct Options {
        var part: SyntheticScene.Part = .rock
        var views = 72
        var width = 1600
        var height = 1200
        var radius: Float = 0.06 // 12 cm nominal diameter (stone only)
        var withDepth = true
        var depthSource: DepthSource = .lidar
        var depthWidth = 256
        var depthHeight = 192
        var verticalFOVDegrees: Float = 45
        /// Part resting on the calibration sheet (A4); cameras only above the table.
        var withSheet = false
        /// Actual printer scale (horizontal, vertical) to simulate a badly printed sheet.
        var printScale: SIMD2<Double> = [1, 1]
        /// Part lifted on three risers of this height (mm), with the sheet.
        var raised = 0.0
        /// Simulated guided capture: ARKit-like poses (world with arbitrary heading and origin, Y along gravity), with an
        /// IMU scale error and noise, and the part data the iPhone would measure.
        var arkit = false
        var arkitScaleError = 0.0
        var arkitNoiseMeters = 0.0015
        /// Per-photo masks (`masks/`): exact ones of the part, or of part + sheet (like the generic segmenter).
        var masks: MaskKind?
    }

    enum MaskKind: String { case part, sheet }

    /// Deterministic generator (same poses on every run).
    struct RNG {
        var state: UInt64
        mutating func next() -> Double {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Double(state >> 11) / Double(1 << 53)
        }
        mutating func gaussian() -> Double {
            let u = max(next(), 1e-12), v = next()
            return (-2 * log(u)).squareRoot() * cos(2 * .pi * v)
        }
    }

    struct Truth: Codable {
        var part: SyntheticScene.Part?
        var boundsMinMeters: [Float]
        var boundsMaxMeters: [Float]
        var sizeMillimeters: [Float]
        var views: Int
        var withDepth: Bool
        /// With sheet: what the calipers would measure between A–B and C–D, and the part in the sheet frame (mm).
        var sheetMeasuredHorizontalMillimeters: Double?
        var sheetMeasuredVerticalMillimeters: Double?
        var sizeInSheetFrameMillimeters: [Float]?
        /// Only with the bracket: its nominal measurements in the truth_mm.stl frame.
        var bracket: BracketTruth?
    }

    /// Nominal measurements of the bracket in the `truth_mm.stl` frame (mm, Z up, centered in XY and resting on Z = 0):
    /// what a validation compares with what is measured on the reconstructed STL once aligned.
    struct BracketTruth: Codable {
        var frame = "truth_mm.stl: mm, Z up, centered in XY, bottom face at Z = 0"
        /// Plate: [length X, width Y, thickness Z] and its corners.
        var plateSizeMillimeters: [Double]
        var plateMinMillimeters: [Double]
        var plateMaxMillimeters: [Double]
        /// Vertical through hole (axis parallel to Z): diameter, axis center [x, y] and span [z0, z1].
        var holeDiameterMillimeters: Double
        var holeCenterMillimeters: [Double]
        var holeZRangeMillimeters: [Double]
        /// Cylindrical boss on the plate: diameter, height above the top face, axis center [x, y] and span [z0, z1].
        var bossDiameterMillimeters: Double
        var bossHeightMillimeters: Double
        var bossCenterMillimeters: [Double]
        var bossZRangeMillimeters: [Double]
        /// Distance between the axes of the hole and the boss.
        var holeToBossAxisDistanceMillimeters: Double
        /// Volume with exact circles and that of the faceted truth mesh.
        var volumeCubicMillimeters: Double
        var facetedVolumeCubicMillimeters: Double
        var circleSegments: Int
        var modelling = "a single closed mesh (genus 1) oriented outward: the boss wall starts from the edge "
            + "of a circular opening in the top face (no overlapping shells or internal faces); inscribed polygons"
    }

    static func run(into root: URL, options o: Options) throws {
        var sceneOptions = SyntheticScene.Options()
        sceneOptions.part = o.part
        sceneOptions.radius = o.radius
        sceneOptions.withSheet = o.withSheet
        sceneOptions.printScale = o.printScale
        sceneOptions.raisedMillimeters = o.raised
        sceneOptions.verticalFOVDegrees = o.verticalFOVDegrees
        let scene = try SyntheticScene(options: sceneOptions)
        let mesh = scene.mesh

        var manifest = SessionManifest(name: "Synthetic\(o.part == .bracket ? " bracket" : "") \(o.views) views"
                                           + "\(o.withDepth ? " + LiDAR" : "")\(o.withSheet ? " + sheet" : "")",
                                       captureMode: .heif48, depthSource: o.withDepth ? o.depthSource : .none,
                                       depthStrategy: o.withDepth ? .perPhoto : nil, source: "synth")
        if o.withSheet, o.raised > 0 { manifest.raisedMillimeters = o.raised }
        let folder = try SessionFolder.create(at: root, manifest: manifest)
        let intrinsics = scene.intrinsics(width: o.width, height: o.height)
        let f35 = scene.focalLength35mm(width: o.width, height: o.height)

        let elevations: [Float] = o.withSheet ? [22, 40, 58, 75] : [-30, 5, 35, 65]
        let perRing = max(1, o.views / elevations.count)
        let start = Date()
        var index = 0
        // ARKit world of the pass: rotated in heading and offset relative to the scene, with the IMU scale.
        var rng = RNG(state: 2026)
        let heading = rng.next() * 2 * .pi
        let arkitRotation = simd_double3x3(simd_quatd(angle: heading, axis: [0, 1, 0]))
        let arkitOffset = SIMD3<Double>(rng.next() - 0.5, rng.next() * 0.3 - 0.9, rng.next() - 0.5)
        let imu = 1 + o.arkitScaleError
        func toARKit(_ p: SIMD3<Double>) -> SIMD3<Double> { arkitRotation * (p * imu) + arkitOffset }
        let bounds = mesh.bounds
        let objectCenter = toARKit(SIMD3<Double>((bounds.min + bounds.max) / 2))
        let dome = CaptureDome.standard()
        var capturedTargets = Set<Int>()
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

                if o.arkit {
                    let pose = scene.pose(azimuth: azimuth, elevationDegrees: elevation)
                    let noise = SIMD3(rng.gaussian(), rng.gaussian(), rng.gaussian()) * o.arkitNoiseMeters
                    let position = toARKit(SIMD3<Double>(pose.translation)) + noise
                    let q = pose.quaternion
                    let camera = arkitRotation * simd_double3x3(simd_quatd(ix: Double(q.imag.x), iy: Double(q.imag.y),
                                                                          iz: Double(q.imag.z), r: Double(q.real)))
                    let forward = camera * SIMD3(0, 0, -1)
                    let transform = [camera.columns.0.x, camera.columns.0.y, camera.columns.0.z, 0,
                                     camera.columns.1.x, camera.columns.1.y, camera.columns.1.z, 0,
                                     camera.columns.2.x, camera.columns.2.y, camera.columns.2.z, 0,
                                     position.x, position.y, position.z, 1]
                    shot.arkit = ARKitShotPose(pass: 1, position: Vector3(x: position.x, y: position.y, z: position.z),
                                               forward: Vector3(x: forward.x, y: forward.y, z: forward.z), transform: transform)
                    let view = CaptureDome.direction(camera: position, center: objectCenter)
                    if let hit = dome.nearest(to: view, excluding: []) {
                        shot.domeTarget = hit.target.id
                        if hit.degrees < 9 { capturedTargets.insert(hit.target.id) }
                    }
                }
                if let kind = o.masks {
                    let pose = scene.pose(azimuth: azimuth, elevationDegrees: elevation)
                    let w = o.width / 2, h = o.height / 2
                    let mask = scene.objectMask(pose: pose, width: w, height: h, includeSheet: kind == .sheet)
                    let maskPath = SessionFolder.maskFileName(index: index)
                    try AuxiliaryImageIO.writeMaskTIFF(values: mask, width: w, height: h, to: try folder.resolve(maskPath))
                    shot.maskFile = maskPath
                    shot.maskSHA256 = try FileHasher.sha256Hex(of: try folder.resolve(maskPath))
                }
                if o.withDepth {
                    let pose = scene.pose(azimuth: azimuth, elevationDegrees: elevation)
                    // With the same orientation as the photo (on the iPhone the depth is rotated to the photo's).
                    let (dw, dh) = (o.width >= o.height) == (o.depthWidth >= o.depthHeight) ? (o.depthWidth, o.depthHeight) : (o.depthHeight, o.depthWidth)
                    let depth = scene.depth(pose: pose, width: dw, height: dh)
                    let depthPath = SessionFolder.depthFileName(index: index)
                    try AuxiliaryImageIO.writeDepthTIFF(values: depth, width: dw, height: dh, to: try folder.resolve(depthPath))
                    shot.depthFile = depthPath
                    shot.depthSHA256 = try FileHasher.sha256Hex(of: try folder.resolve(depthPath))
                }
                manifest.shots.append(shot)
            }
        }
        if o.arkit {
            // What the iPhone would measure of the part (with the same scale error as the IMU and a 10% margin).
            let extent = bounds.max - bounds.min
            manifest.guided = GuidedCaptureInfo(passes: [.init(
                id: 1, flipped: false, center: Vector3(x: objectCenter.x, y: objectCenter.y, z: objectCenter.z),
                radius: Double(max(extent.x, extent.z)) / 2 * imu * 1.1, height: Double(extent.y) * imu * 1.1,
                tableHeight: o.withSheet ? toARKit(SIMD3(0, 0, 0)).y : nil, targetsTotal: dome.targets.count,
                capturedTargets: capturedTargets.sorted())], photoSize: .init(width: o.width, height: o.height))
            manifest.captureFinishedAt = start.addingTimeInterval(Double(index) * 2)
            manifest.name += " + ARKit"
        }
        try folder.writeManifest(manifest)

        // Ground truth outside the contract (only for validation).
        let b = mesh.bounds
        let truthDir = root.appending(path: "truth", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: truthDir, withIntermediateDirectories: true)
        let size = (b.max - b.min) * 1000
        let truth = Truth(part: o.part, boundsMinMeters: [b.min.x, b.min.y, b.min.z], boundsMaxMeters: [b.max.x, b.max.y, b.max.z],
                          sizeMillimeters: [size.x, size.y, size.z], views: index, withDepth: o.withDepth,
                          sheetMeasuredHorizontalMillimeters: o.withSheet ? CalibrationSheet.nominalCheckDistance * o.printScale.x : nil,
                          sheetMeasuredVerticalMillimeters: o.withSheet ? CalibrationSheet.nominalCheckDistance * o.printScale.y : nil,
                          // Sheet frame: x = x, y = −z, z = y (height above the sheet).
                          sizeInSheetFrameMillimeters: o.withSheet ? [size.x, size.z, size.y] : nil,
                          bracket: o.part == .bracket ? bracketTruth(sceneOptions.bracket, bounds: b) : nil)
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        try e.encode(truth).write(to: truthDir.appending(path: "truth.json"))
        try STLWriter.writeBinary(mesh: mesh, to: truthDir.appending(path: "truth_mm.stl"), options: .millimeters(calibrationFactor: 1))
    }

    /// Nominal measurements of the bracket brought into the `truth_mm.stl` frame.
    static func bracketTruth(_ k: SyntheticBracket, bounds b: (min: SIMD3<Float>, max: SIMD3<Float>)) -> BracketTruth {
        let toSTL = stlFrame(bounds: b)
        // Part frame (mm, Y up, footprint centered in XZ) → scene (m): the bottom face is the lowest point.
        func scene(_ x: Double, _ y: Double, _ z: Double) -> SIMD3<Double> { SIMD3(x / 1000, Double(b.min.y) + y / 1000, z / 1000) }
        func round(_ v: Double) -> Double { (v * 1e4).rounded() / 1e4 + 0 } // the STL stores Float: drop the noise (and the −0)
        let lo = toSTL(scene(-k.plateLength / 2, 0, k.plateWidth / 2)), hi = toSTL(scene(k.plateLength / 2, k.plateThickness, -k.plateWidth / 2))
        let hole0 = toSTL(scene(k.holeCenter.x, 0, k.holeCenter.y)), hole1 = toSTL(scene(k.holeCenter.x, k.plateThickness, k.holeCenter.y))
        let boss0 = toSTL(scene(k.bossCenter.x, k.plateThickness, k.bossCenter.y)), boss1 = toSTL(scene(k.bossCenter.x, k.totalHeight, k.bossCenter.y))
        return BracketTruth(
            plateSizeMillimeters: [k.plateLength, k.plateWidth, k.plateThickness],
            plateMinMillimeters: [lo.x, lo.y, lo.z].map(round), plateMaxMillimeters: [hi.x, hi.y, hi.z].map(round),
            holeDiameterMillimeters: k.holeDiameter, holeCenterMillimeters: [hole0.x, hole0.y].map(round),
            holeZRangeMillimeters: [hole0.z, hole1.z].map(round),
            bossDiameterMillimeters: k.bossDiameter, bossHeightMillimeters: k.bossHeight,
            bossCenterMillimeters: [boss0.x, boss0.y].map(round), bossZRangeMillimeters: [boss0.z, boss1.z].map(round),
            holeToBossAxisDistanceMillimeters: round(simd_distance(k.holeCenter, k.bossCenter)),
            volumeCubicMillimeters: round(k.volume), facetedVolumeCubicMillimeters: round(k.facetedVolume), circleSegments: k.segments)
    }

    /// The same as what `STLWriter` does with `.millimeters(calibrationFactor: 1)`: (x, y, z) → (x, −z, y) in mm, centered
    /// in XY and resting on Z = 0 according to the mesh bounds.
    static func stlFrame(bounds b: (min: SIMD3<Float>, max: SIMD3<Float>)) -> (SIMD3<Double>) -> SIMD3<Double> {
        let lo = SIMD3<Double>(Double(b.min.x), -Double(b.max.z), Double(b.min.y)) * 1000
        let hi = SIMD3<Double>(Double(b.max.x), -Double(b.min.z), Double(b.max.y)) * 1000
        let shift = SIMD3(-(lo.x + hi.x) / 2, -(lo.y + hi.y) / 2, -lo.z)
        return { p in SIMD3(p.x, -p.z, p.y) * 1000 + shift }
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
