import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import RealityKit
import simd
import Testing
import UniformTypeIdentifiers
@testable import ReconEngine
@testable import ScanCore

private func tempDir(_ name: String = #function) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appending(path: "reconkit-tests/\(name.filter(\.isLetter))-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func quality(_ v: Double, high: Double = 0, low: Double = 0) -> FrameQuality {
    FrameQuality(laplacianVariance: v, lumaMean: 0.5, lumaVariance: 0.05, clippedHighFraction: high,
                 clippedLowFraction: low, analysisSize: .init(width: 2048, height: 1536))
}

@Suite("Automatic pruning")
struct CurationTests {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    func shot(_ i: Int, at seconds: Double, yaw: Double? = nil, ring: CaptureRing = .mid, depth: Bool = false) -> ShotRecord {
        ShotRecord(index: i, frameFile: "frames/\(i).heic", sha256: "", byteCount: 0,
                   depthFile: depth ? "depth/\(i)_depth.tif" : nil, ring: ring, yawDegrees: yaw,
                   capturedAt: t0.addingTimeInterval(seconds))
    }

    @Test func dropsBlurredBurnedAndKeepsSharpestOfBurst() {
        var opts = Curation.Options()
        opts.minimumKept = 0
        let shots = [
            shot(1, at: 0, yaw: 0), shot(2, at: 0.4, yaw: 1), shot(3, at: 0.8, yaw: 2), // burst
            shot(4, at: 5, yaw: 30), shot(5, at: 10, yaw: 60), shot(6, at: 15, yaw: 90),
        ]
        let q: [Int: FrameQuality] = [1: quality(1.0), 2: quality(1.4), 3: quality(1.1),
                                      4: quality(0.2), 5: quality(1.0, high: 0.4), 6: quality(1.2)]
        let d = Dictionary(uniqueKeysWithValues: Curation.prune(shots: shots, quality: q, options: opts).map { ($0.index, $0) })
        #expect(d[2]!.keep && d[6]!.keep)
        #expect(!d[1]!.keep && d[1]!.reason!.range(of: "#2") != nil)
        #expect(!d[3]!.keep)
        #expect(!d[4]!.keep && d[4]!.reason!.hasPrefix("Out of focus"))
        #expect(!d[5]!.keep && d[5]!.reason!.hasPrefix("Blown out"))
    }

    @Test func depthShotsNeverCompeteWithHighResShots() {
        var opts = Curation.Options()
        opts.minimumKept = 0
        let shots = [shot(1, at: 0, yaw: 0), shot(2, at: 0.6, yaw: 0, depth: true)]
        let q: [Int: FrameQuality] = [1: quality(1.0), 2: quality(0.6)]
        let decisions = Curation.prune(shots: shots, quality: q, options: opts)
        #expect(decisions.filter { !$0.keep }.isEmpty)
    }

    @Test func differentYawOrRingIsNotABurst() {
        var opts = Curation.Options()
        opts.minimumKept = 0
        let shots = [shot(1, at: 0, yaw: 0), shot(2, at: 0.5, yaw: 15), shot(3, at: 1.0, yaw: 15, ring: .high)]
        let q: [Int: FrameQuality] = [1: quality(1), 2: quality(1.1), 3: quality(0.9)]
        let decisions = Curation.prune(shots: shots, quality: q, options: opts)
        #expect(decisions.filter { !$0.keep }.isEmpty)
    }

    @Test func safetyFloorRecoversBestRejected() {
        var opts = Curation.Options()
        opts.minimumKept = 3
        let shots = (1...4).map { shot($0, at: Double($0) * 10) }
        let q: [Int: FrameQuality] = [1: quality(1), 2: quality(0.1), 3: quality(0.2), 4: quality(0.05)]
        let d = Curation.prune(shots: shots, quality: q, options: opts)
        #expect(d.filter(\.keep).map(\.index) == [1, 2, 3])
    }

    @Test func pitchFromGravity() {
        #expect(abs(QualityAnalyzer.pitchDegrees(gravity: .init(x: 0, y: -1, z: 0))) < 1e-9) // vertical, looking straight ahead
        #expect(abs(QualityAnalyzer.pitchDegrees(gravity: .init(x: 0, y: -0.7071, z: -0.7071)) + 45) < 0.01) // 45° down
    }
}

@Suite("Samples for RealityKit")
struct SampleFactoryTests {
    /// 400×300 JPEG saved with EXIF orientation 6 (iPhone portrait).
    func writeRotatedJPEG(to url: URL) throws {
        let ctx = CGContext(data: nil, width: 400, height: 300, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(CGColor(red: 0.8, green: 0.2, blue: 0.1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 400, height: 300))
        let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, [
            kCGImagePropertyOrientation: 6,
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifFocalLenIn35mmFilm: 26],
        ] as CFDictionary)
        #expect(CGImageDestinationFinalize(dest))
    }

    @Test func samplesAreUprightDownscaledAndCarryMetadataGravityAndDepth() throws {
        let root = try tempDir()
        var manifest = SessionManifest(name: "t", captureMode: .heif48, depthSource: .lidar, depthStrategy: .perPhoto)
        let folder = try SessionFolder.create(at: root, manifest: manifest)
        try writeRotatedJPEG(to: try folder.resolve("frames/0001.jpg"))
        try AuxiliaryImageIO.writeDepthTIFF(values: .init(repeating: 0.3, count: 48 * 64), width: 48, height: 64,
                                            to: try folder.resolve("depth/0001_depth.tif"))
        manifest.shots = [ShotRecord(index: 1, frameFile: "frames/0001.jpg", sha256: "", byteCount: 0,
                                     depthFile: "depth/0001_depth.tif", gravity: .init(x: 0, y: -1, z: 0), ring: .mid)]
        try folder.writeManifest(manifest)

        let full = try SampleFactory(folder: folder, options: .init()).makeSample(for: manifest.shots[0])
        #expect(CVPixelBufferGetWidth(full.image) == 300) // rotated: 400×300 → 300×400
        #expect(CVPixelBufferGetHeight(full.image) == 400)
        #expect(full.gravity?.y == -1)
        #expect(full.depthDataMap.map(CVPixelBufferGetPixelFormatType) == kCVPixelFormatType_DepthFloat32)
        #expect(full.metadata[kCGImagePropertyOrientation as String] as? Int == 1)
        let exif = full.metadata[kCGImagePropertyExifDictionary as String] as? [String: Any]
        #expect(exif?[kCGImagePropertyExifFocalLenIn35mmFilm as String] as? Int == 26)

        let small = try SampleFactory(folder: folder, options: .init(maxLongSide: 200, useGravity: false, useDepth: false))
            .makeSample(for: manifest.shots[0])
        #expect(CVPixelBufferGetWidth(small.image) == 150)
        #expect(CVPixelBufferGetHeight(small.image) == 200)
        #expect(small.gravity == nil && small.depthDataMap == nil)
        // The color survives the MPS downscale (BGRA: dominant red).
        CVPixelBufferLockBaseAddress(small.image, .readOnly)
        let px = CVPixelBufferGetBaseAddress(small.image)!.assumingMemoryBound(to: UInt8.self)
        #expect(px[2] > 150 && px[0] < 80)
        CVPixelBufferUnlockBaseAddress(small.image, .readOnly)
    }

    @Test func settingsTranslateToRealityKit() {
        var s = ReconSettings()
        s.detail = .custom
        s.customMaxPolygons = 123_000
        s.customTextureDimension = .eightK
        s.customTextureMaps = [.diffuse, .normal]
        s.featureSensitivity = .high
        s.sampleOrdering = .sequential
        s.objectMasking = false
        s.meshPrimitive = .quad
        s.ignoreBoundingBox = true
        let c = s.configuration(checkpointDirectory: nil)
        #expect(c.featureSensitivity == .high)
        #expect(c.sampleOrdering == .sequential)
        #expect(c.isObjectMaskingEnabled == false)
        #expect(c.meshPrimitive == .quad)
        #expect(c.ignoreBoundingBox)
        #expect(c.customDetailSpecification.maximumPolygonCount == 123_000)
        #expect(c.customDetailSpecification.maximumTextureDimension == .eightK)
        #expect(c.customDetailSpecification.outputTextureMaps == [.diffuseColor, .normal])
        #expect(s.requestDetail == .custom)
    }

    @Test func memoryDefaults() {
        let small = ReconSettings.defaults(physicalMemory: 24 << 30)
        #expect(small.detail == .custom && small.maxInputLongSide == 6048)
        let big = ReconSettings.defaults(physicalMemory: 64 << 30)
        #expect(big.detail == .full && big.maxInputLongSide == nil)
    }
}

@Suite("LiDAR fusion and STL end to end (real files)")
struct FusionPipelineTests {
    /// Simulates RealityKit's output: OBJ of a 5 cm "model" sphere, poses and LiDAR depth of a real part 1.6× larger. Then:
    /// LiDAR scale → STL in mm, and verification with calipers.
    @Test func lidarScaleThenSTLInMillimeters() throws {
        let trueFactor: Float = 1.6
        let root = try tempDir()
        var manifest = SessionManifest(name: "sphere", captureMode: .heif48, depthSource: .lidar, depthStrategy: .perPhoto)
        let folder = try SessionFolder.create(at: root, manifest: manifest)
        try FileManager.default.createDirectory(at: folder.modelOBJDirectory, withIntermediateDirectories: true)

        // Model mesh (radius 0.05) written as OBJ.
        var obj = ""
        let segments = 40, rings = 20, r: Float = 0.05
        for ri in 0...rings {
            let phi = Float.pi * Float(ri) / Float(rings)
            for si in 0...segments {
                let th = 2 * Float.pi * Float(si) / Float(segments)
                obj += "v \(r * sin(phi) * cos(th)) \(r * cos(phi)) \(r * sin(phi) * sin(th))\n"
            }
        }
        for ri in 0..<rings {
            for si in 0..<segments {
                let a = ri * (segments + 1) + si + 1, b = a + segments + 1
                obj += "f \(a) \(b) \(a + 1)\nf \(a + 1) \(b) \(b + 1)\n"
            }
        }
        try obj.write(to: folder.modelOBJDirectory.appending(path: "baked_mesh.obj"), atomically: true, encoding: .utf8)
        let modelMesh = try OBJReader.read(url: folder.modelOBJDirectory.appending(path: "baked_mesh.obj")).mesh
        let real = RayMesh(mesh: modelMesh.scaled(by: trueFactor))

        // Cameras around it, OpenGL convention, intrinsics of a 1920×2560 portrait image scaled to the 48×64 depth.
        let k = CameraIntrinsics(fx: 2000, fy: 2000, cx: 960, cy: 1280, referenceSize: .init(width: 1920, height: 2560))
        let kd = k.scaled(to: .init(width: 48, height: 64))
        var entries: [PoseFile.Entry] = []
        for i in 1...6 {
            let a = Float(i) * .pi / 3
            let eye = SIMD3<Float>(cos(a) * 0.25, 0.05, sin(a) * 0.25)
            let f = simd_normalize(-eye), right = simd_normalize(simd_cross(f, [0, 1, 0])), up = simd_cross(right, f)
            let q = simd_quatf(simd_float3x3(columns: (right, up, -f)))
            entries.append(.init(id: i, pose: CameraPose(translation: eye, rotation: q)))
            var depth = [Float](repeating: 0, count: 48 * 64)
            for v in 0..<64 {
                for u in 0..<48 {
                    let dir = SIMD3<Float>((Float(u) + 0.5 - Float(kd.cx)) / Float(kd.fx), -(Float(v) + 0.5 - Float(kd.cy)) / Float(kd.fy), -1)
                    if let hit = real.intersect(origin: eye * trueFactor, direction: q.act(dir)) { depth[v * 48 + u] = hit.distance }
                }
            }
            let path = SessionFolder.depthFileName(index: i)
            try AuxiliaryImageIO.writeDepthTIFF(values: depth, width: 48, height: 64, to: try folder.resolve(path))
            manifest.shots.append(ShotRecord(index: i, frameFile: "frames/\(SessionFolder.padded(i)).heic", sha256: "",
                                             byteCount: 0, depthFile: path, intrinsics: k, ring: .mid))
        }
        try folder.writeManifest(manifest)
        try ScanJSON.encoder().encode(PoseFile(entries: entries)).write(to: folder.posesURL)

        let report = try DepthFusion.estimateAndStore(folder: folder)
        #expect(report.shotsWithPose == 6)
        #expect(abs(report.result.estimate.factor - Double(trueFactor)) < 0.01)
        let stored = try folder.readManifest()
        #expect(stored.effectiveScale.source == .lidar)

        // STL: the real diameter is 2 × 0.05 × 1.6 = 0.16 m = 160 mm.
        let stl = try STLExport.export(folder: folder)
        #expect(stl.source == .lidar)
        #expect(abs(stl.summary.size.x - 160) < 2)
        #expect(abs(stl.summary.size.z - 160) < 2)
        #expect(abs(stl.summary.boundsMin.z) < 1e-3)
        // It comes out repaired by default (print preparation): the degenerate triangles at the poles are gone.
        let written = try STLReader.readBinary(url: stl.url).triangles.count
        #expect(written <= modelMesh.triangleCount && written >= modelMesh.triangleCount * 90 / 100, "\(written) of \(modelMesh.triangleCount)")
        #expect(stl.prep.repair?.watertight == true)

        // Verification with calipers: 2 model points at opposite poles, measured at 160.4 mm.
        try folder.updateManifest {
            $0.calibration = try Calibration.make(pointA: [0, 0.05, 0], pointB: [0, -0.05, 0], measuredMillimeters: 160.4)
        }
        let verified = try folder.readManifest()
        #expect(verified.effectiveScale.source == .lidar)
        #expect(verified.scaleDiscrepancy! < 0.01)
    }

    @Test func plyHeaderAndSize() throws {
        let url = try tempDir().appending(path: "c.ply")
        try PLYWriter.write(points: [([1, 2, 3], [255, 0, 0, 255]), ([4, 5, 6], [0, 255, 0, 255])], to: url)
        let data = try Data(contentsOf: url)
        let header = String(decoding: data.prefix(200), as: UTF8.self)
        #expect(header.contains("element vertex 2"))
        let headerEnd = data.range(of: Data("end_header\n".utf8))!.upperBound
        #expect(data.count - headerEnd == 2 * 15)
    }

    @Test func photogrammetryIsSupportedHere() {
        // M4 Pro / M1 Max: it must be available; records the machine's limits.
        #expect(PhotogrammetrySession.isSupported)
        let limits = PhotogrammetrySession.limits
        #expect(limits.maximumInputImageDimension > 0)
        print("RealityKit limits: \(limits.maximumInputImageDimension) px, \(limits.maximumNumberOfInputImages) photos")
    }
}

@Suite("Calibration sheet end to end (files)")
struct MarkerFusionTests {
    /// Simulated session: detection cache + poses as RealityKit would leave them, and a 40×40×30 mm box on the sheet
    /// expressed in the (arbitrary) model system.
    @Test func estimatesStoresAndExportsAlignedSTL() async throws {
        let trueFactor = 0.3125
        let r = simd_quatd(angle: 1.1, axis: simd_normalize(SIMD3(0.4, 0.2, 1)))
        let t = SIMD3<Double>(-8, 14, 3)
        func toModel(_ sheet: SIMD3<Double>) -> SIMD3<Float> { SIMD3<Float>(r.inverse.act(sheet - t) / (1000 * trueFactor)) }

        let root = try tempDir()
        var manifest = SessionManifest(name: "sheet", captureMode: .heif48)
        let folder = try SessionFolder.create(at: root, manifest: manifest)
        var frames: [MarkerFrame] = []
        var poses: [PoseFile.Entry] = []
        let f = 0.8 * 4032, cx = 1512.0, cy = 2016.0
        for i in 1...30 {
            let az = Double(i) / 30 * 2 * .pi, el = [35.0, 55][i % 2] * .pi / 180
            let eye = SIMD3(cos(el) * cos(az), cos(el) * sin(az), sin(el)) * 380
            let fwd = simd_normalize(-eye), right = simd_normalize(simd_cross(fwd, [0, 0, 1])), up = simd_cross(right, fwd)
            let cam = simd_double3x3(columns: (right, up, -fwd))
            var sightings: [MarkerSighting] = []
            for m in CalibrationSheet.markers {
                let c = cam.transpose * (SIMD3(m.center.x, m.center.y, 0) - eye)
                let px = SIMD2(cx + f * c.x / -c.z, cy - f * c.y / -c.z)
                if px.x > 0, px.y > 0, px.x < 3024, px.y < 4032 {
                    sightings.append(MarkerSighting(id: m.id, center: [px.x, px.y], corners: []))
                }
            }
            let ring: CaptureRing = i > 27 ? .flipped : .mid
            if ring == .flipped { sightings = sightings.map { var s = $0; s.center[0] += 300; return s } } // sheet moved
            let sha = "sha\(i)"
            frames.append(MarkerFrame(index: i, sha256: sha, width: 3024, height: 4032, sightings: sightings, focal35mm: 26))
            manifest.shots.append(ShotRecord(index: i, frameFile: "frames/\(SessionFolder.padded(i)).heic", sha256: sha, byteCount: 0, ring: ring))
            let q = simd_quatd(simd_double3x3(r.inverse) * cam)
            poses.append(.init(id: i, pose: CameraPose(translation: toModel(eye),
                                                       rotation: simd_quatf(ix: Float(q.imag.x), iy: Float(q.imag.y), iz: Float(q.imag.z), r: Float(q.real)))))
        }
        try folder.writeManifest(manifest)
        try JSONEncoder().encode(MarkerCache(detectorVersion: MarkerDetector.version, frames: frames))
            .write(to: folder.exportsDirectory.appending(path: "markers.json"))
        try ScanJSON.encoder().encode(PoseFile(entries: poses)).write(to: folder.posesURL)

        // Box on the sheet (mm, sheet system) → OBJ in model coordinates.
        try FileManager.default.createDirectory(at: folder.modelOBJDirectory, withIntermediateDirectories: true)
        var obj = ""
        for z in [0.0, 30] { for y in [-20.0, 20] { for x in [-20.0, 20] {
            let v = toModel(SIMD3(x, y, z)); obj += "v \(v.x) \(v.y) \(v.z)\n"
        } } }
        obj += "f 1 2 4 3\nf 5 7 8 6\nf 1 5 6 2\nf 3 4 8 7\nf 1 3 7 5\nf 2 6 8 4\n"
        try obj.write(to: folder.modelOBJDirectory.appending(path: "baked_mesh.obj"), atomically: true, encoding: .utf8)

        let report = try await MarkerFusion.estimateAndStore(folder: folder, sheet: CalibrationSheetInfo(
            measuredHorizontalMillimeters: 140, measuredVerticalMillimeters: 140))
        #expect(report.framesScanned == 27) // the flipped pass does not count
        let e = try #require(try folder.readManifest().markerScale)
        #expect(abs(e.factor / trueFactor - 1) < 0.001)
        #expect(abs(e.focalNormalized / 0.8 - 1) < 0.01)

        let stl = try STLExport.export(folder: folder)
        #expect(stl.source == .markers && stl.alignedToSheet)
        #expect(simd_length(stl.summary.size - SIMD3(40, 40, 30)) < 0.2)
        #expect(abs(stl.summary.boundsMin.z) < 1e-3)

        // The same scan if the printer had shrunk the sheet to 92% without anyone measuring it, and the depth sensor saying so.
        func scale(depth: Double, sheet: CalibrationSheetInfo) async throws -> (factor: Double, sheet: CalibrationSheetInfo, warning: String?) {
            try folder.updateManifest {
                $0.depthScale = DepthScaleEstimate(factor: depth, relativeMAD: 0.002, samplesUsed: 1000, shotsUsed: 10, residualRMSMillimeters: 0.3, residualP90Millimeters: 0.5)
            }
            let r = try await MarkerFusion.estimateCheckingSize(folder: folder, sheet: sheet)
            let m = try #require(try folder.readManifest().markerScale)
            return (m.factor, m.sheet, r.warning)
        }
        let unmeasured = try await scale(depth: trueFactor * 0.92, sheet: CalibrationSheetInfo())
        #expect(abs(unmeasured.factor / (trueFactor * 0.92) - 1) < 0.002)
        #expect(unmeasured.sheet.method == .estimated && unmeasured.warning?.contains("129 mm") == true)
        // What was calculated once is worked out again: with the depth of another scan that says 100%, it goes back to 140.
        let again = try await scale(depth: trueFactor, sheet: unmeasured.sheet)
        #expect(abs(again.factor / trueFactor - 1) < 0.002 && !again.sheet.isMeasured && again.warning == nil)
        // If someone measured it, the measurement stands, with a warning.
        let told = CalibrationSheetInfo(measuredHorizontalMillimeters: 140, measuredVerticalMillimeters: 140, method: .ruler)
        let measured = try await scale(depth: trueFactor * 0.92, sheet: told)
        #expect(abs(measured.factor / trueFactor - 1) < 0.002 && measured.sheet == told && measured.warning?.contains("129 mm") == true)
    }
}
