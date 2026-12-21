import Foundation
import Testing
@testable import ScanCore

@Suite("Contrato de sesión")
struct SessionTests {
    @Test func manifestRoundTripPreservesEverything() throws {
        let root = try TestSupport.temporaryDirectory()
        var manifest = SessionManifest(name: "Soporte", captureMode: .bayerRaw12, depthSource: .lidar, depthStrategy: .alternating)
        manifest.camera = LockedCameraParameters(
            deviceModel: "iPhone15,4", deviceType: "AVCaptureDeviceTypeBuiltInWideAngleCamera", lensPosition: 0.62,
            exposureDurationSeconds: 1 / 120, iso: 64, whiteBalanceGains: .init(red: 2, green: 1, blue: 1.6),
            photoDimensions: .init(width: 4032, height: 3024), focalLength35mmEquivalent: 26)
        manifest.shots = [ShotRecord(
            index: 1, frameFile: "frames/0001.dng", sha256: "abc", byteCount: 10,
            maskFile: "masks/0001_mask.tif", depthFile: "depth/0001_depth.tif", depthSHA256: "def",
            intrinsics: CameraIntrinsics(fx: 2800, fy: 2800, cx: 1512, cy: 2016, referenceSize: .init(width: 3024, height: 4032)),
            gravity: Vector3(x: 0, y: -1, z: 0), ring: .high, yawDegrees: 45, pitchDegrees: -30)]
        manifest.depthScale = DepthScaleEstimate(factor: 1.01, relativeMAD: 0.004, samplesUsed: 900, shotsUsed: 30,
                                                 residualRMSMillimeters: 1.2, residualP90Millimeters: 2.1)
        manifest.createdAt = ScanJSON.roundedToMilliseconds(manifest.createdAt)
        manifest.shots[0].capturedAt = ScanJSON.roundedToMilliseconds(Date())
        manifest.depthScale!.estimatedAt = ScanJSON.roundedToMilliseconds(Date())
        let folder = try SessionFolder.create(at: root, manifest: manifest)
        let read = try folder.readManifest()
        #expect(read == manifest)
        // Precisión de milisegundos conservada (la necesita la poda por ráfagas).
        let raw = try String(contentsOf: folder.manifestURL, encoding: .utf8)
        #expect(raw.contains("."))
        #expect(read.hasDepth)
    }

    @Test func oldManifestWithoutNewFieldsStillDecodes() throws {
        let json = """
        {"schemaVersion":1,"sessionID":"\(UUID().uuidString)","name":"v1","createdAt":"2026-12-01T10:00:00Z",
         "captureMode":"heif48","shots":[{"index":1,"frameFile":"frames/0001.heic","sha256":"x","byteCount":5}]}
        """
        let m = try ScanJSON.decoder().decode(SessionManifest.self, from: Data(json.utf8))
        #expect(m.depthSource == .none)
        #expect(m.shots[0].ring == .detail)
        #expect(m.shots[0].excluded == false)
        #expect(m.effectiveScale.source == .none)
        #expect(m.effectiveScale.factor == 1)
    }

    @Test func futureSchemaIsRejected() {
        let json = """
        {"schemaVersion":99,"sessionID":"\(UUID().uuidString)","name":"x","createdAt":"2026-12-01T10:00:00Z","captureMode":"heif48"}
        """
        #expect(throws: ScanCoreError.unsupportedSchemaVersion(99)) {
            try ScanJSON.decoder().decode(SessionManifest.self, from: Data(json.utf8))
        }
    }

    @Test func lidarScaleWinsByDefaultAndCaliperVerifies() {
        var m = SessionManifest(name: "x", captureMode: .heif48)
        m.calibration = ScaleCalibration(pointA: .init(x: 0, y: 0, z: 0), pointB: .init(x: 0.05, y: 0, z: 0),
                                         measuredMillimeters: 51, factor: 1.02)
        #expect(m.effectiveScale.source == .caliper)
        m.depthScale = DepthScaleEstimate(factor: 1.0, relativeMAD: 0.01, samplesUsed: 100, shotsUsed: 5,
                                          residualRMSMillimeters: 1, residualP90Millimeters: 2)
        #expect(m.effectiveScale.source == .lidar)
        #expect(abs(m.scaleDiscrepancy! - 0.02 / 1.02) < 1e-9)
        m.preferredScaleSource = .caliper
        #expect(m.effectiveScale.factor == 1.02)
    }

    @Test(arguments: ["session.json", "frames/0001.heic", "masks/0001_mask.tif", "depth/0001_depth.tif", "meta/0001.json"])
    func validPathsAreAccepted(_ path: String) throws {
        try SessionFolder.validateRelativePath(path)
    }

    @Test(arguments: ["../x", "frames/../../etc/passwd", "/etc/passwd", "frames/a/b.heic", "other/0001.heic",
                      "frames/.hidden", "frames/..", "", "frames/", "frames\\0001.heic"])
    func dangerousPathsAreRejected(_ path: String) {
        #expect(throws: ScanCoreError.invalidPath(path)) { try SessionFolder.validateRelativePath(path) }
    }

    @Test func sha256MatchesKnownVectorAndStreams() throws {
        #expect(FileHasher.sha256Hex(of: Data("abc".utf8)) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        let url = try TestSupport.temporaryDirectory().appending(path: "big.bin")
        let data = Data((0..<3_000_000).map { UInt8($0 % 251) })
        try data.write(to: url)
        #expect(try FileHasher.sha256Hex(of: url, chunkSize: 65_536) == FileHasher.sha256Hex(of: data))
    }

    @Test func integrityDetectsTamperingAndMissingFiles() throws {
        let (folder, manifest) = try TestSupport.makeSession(at: TestSupport.temporaryDirectory(), count: 3)
        #expect(folder.verifyIntegrity(manifest).isEmpty)
        try Data("x".utf8).write(to: try folder.resolve(manifest.shots[0].frameFile))
        try FileManager.default.removeItem(at: try folder.resolve(manifest.shots[2].frameFile))
        let issues = folder.verifyIntegrity(manifest)
        #expect(issues.map(\.index) == [1, 3])
    }

    @Test func importLooseImagesBuildsManifest() throws {
        let src = try TestSupport.temporaryDirectory()
        for name in ["IMG_0010.HEIC", "IMG_0002.HEIC", "notes.txt", "IMG_0003.jpg"] {
            try Data(name.utf8).write(to: src.appending(path: name))
        }
        let dest = try TestSupport.temporaryDirectory().appending(path: "s")
        let folder = try SessionFolder.importLooseImages(from: src, into: dest)
        let m = try folder.readManifest()
        #expect(m.shots.count == 3)
        #expect(m.shots.map(\.frameFile) == ["frames/0001.heic", "frames/0002.jpg", "frames/0003.heic"])
        #expect(folder.verifyIntegrity(m).isEmpty)
    }

    @Test func intrinsicsFollowEXIFRotation() {
        // Sensor 4032×3024 (horizontal). Orientación 6: se muestra girada 90° en sentido horario.
        let k = CameraIntrinsics(fx: 3000, fy: 3100, cx: 2000, cy: 1500, referenceSize: .init(width: 4032, height: 3024))
        let r = k.applyingEXIFOrientation(6)
        #expect(r.referenceSize == PixelSize(width: 3024, height: 4032))
        // Un punto 3D proyectado en el sensor y luego girado debe coincidir con la proyección con intrínsecos girados.
        let X = 0.1, Y = -0.05, Z = 1.0
        let u = k.fx * X / Z + k.cx, v = k.fy * Y / Z + k.cy
        // Giro 90° horario de la imagen: (u, v) → (H − v, u)
        let expected = (3024 - v, u)
        // En el marco girado la cámara ve (X', Y') = (−Y, X).
        let u2 = r.fx * (-Y) / Z + r.cx, v2 = r.fy * X / Z + r.cy
        #expect(abs(u2 - expected.0) < 1e-9)
        #expect(abs(v2 - expected.1) < 1e-9)
        let half = r.scaled(to: .init(width: 1512, height: 2016))
        #expect(half.fx == r.fx / 2 && half.cy == r.cy / 2)
    }
}

@Suite("Profundidad estéreo")
struct StereoDepthSessionTests {
    @Test func stereoDepthIsNotLiDAR() throws {
        var m = SessionManifest(name: "estéreo", captureMode: .heif48)
        m.depthSource = .stereo
        var shot = ShotRecord(index: 1, frameFile: "frames/0001.heic", sha256: "a", byteCount: 1, ring: .low)
        shot.depthFile = "depth/0001_depth.tif"
        shot.depthAccuracy = "relative"
        m.shots = [shot]
        // No entra en la escala LiDAR ni en la reconstrucción; sí en la comprobación estéreo.
        #expect(!m.hasDepth)
        #expect(m.hasStereoDepth)
        let data = try ScanJSON.encoder().encode(m)
        let back = try ScanJSON.decoder().decode(SessionManifest.self, from: data)
        #expect(back.depthSource == .stereo && back.shots[0].depthAccuracy == "relative")
    }
}

@Suite("Profundidad por foto")
struct PerShotDepthTests {
    @Test func mixedScanUsesOnlyMetricDepth() {
        var m = SessionManifest(name: "combinado", captureMode: .heif48)
        func shot(_ i: Int, _ source: DepthSource?, accuracy: String? = "absolute") -> ShotRecord {
            var s = ShotRecord(index: i, frameFile: "frames/\(SessionFolder.padded(i)).heic", sha256: "\(i)", byteCount: 1, ring: .low)
            if let source {
                s.depthFile = SessionFolder.depthFileName(index: i)
                s.depthSource = source
                s.depthAccuracy = accuracy
            }
            return s
        }
        m.shots = [shot(1, nil), shot(2, .truedepth), shot(3, .stereo), shot(4, .truedepth, accuracy: "relative")]
        // Guiada sin profundidad + TrueDepth métrica + estéreo (solo comprobación) + una relativa.
        #expect(m.hasDepth)
        #expect(m.hasStereoDepth)
        #expect(m.shots.filter { m.hasMetricDepth($0) }.map(\.index) == [2])
        #expect(m.depthSourcesUsed == [.stereo, .truedepth])
        // Una sesión LiDAR antigua (sin fuente por foto) sigue contando como métrica.
        var old = SessionManifest(name: "lidar", captureMode: .heif48, depthSource: .lidar)
        var s = ShotRecord(index: 1, frameFile: "frames/0001.heic", sha256: "a", byteCount: 1, ring: .low)
        s.depthFile = "depth/0001_depth.tif"
        old.shots = [s]
        #expect(old.hasDepth && !old.hasStereoDepth)
    }
}

@Suite("Codificación de la profundidad")
struct DepthEncodingTests {
    /// Escena de 60 × 80: la pieza (un rectángulo centrado) a 0,17 m y el fondo a 0,7 m.
    static func scene(_ encoding: DepthEncoding) -> (values: [Float], w: Int, h: Int, inside: (Int, Int) -> Bool) {
        let (w, h) = (60, 80)
        let inside: (Int, Int) -> Bool = { x, y in (20..<40).contains(x) && (25..<70).contains(y) }
        var v = [Float](repeating: 0, count: w * h)
        for y in 0..<h { for x in 0..<w {
            let meters: Float = inside(x, y) ? 0.17 : (y < 5 ? .nan : 0.7)
            v[y * w + x] = encoding == .meters ? meters : 1 / meters + DepthEncoding.trueDepthOffset
        } }
        return (v, w, h, inside)
    }

    @Test func thePartBeingNearerTellsDepthFromDisparity() throws {
        for truth in [DepthEncoding.meters, .inverseMeters] {
            let s = Self.scene(truth)
            let vote = try #require(DepthEncodingCheck.vote(values: s.values, width: s.w, height: s.h, inside: s.inside))
            #expect(vote.says == truth)
            let meters = truth.meters(s.values)
            #expect(abs(meters[50 * s.w + 30] - 0.17) < 1e-5 && abs(meters[50 * s.w + 5] - 0.7) < 1e-5)
        }
        // Mayoría; empate o sin votos, sin decisión.
        let m = DepthEncodingCheck.Vote(inside: 0.2, outside: 0.7, says: .meters)
        let i = DepthEncodingCheck.Vote(inside: 5, outside: 1.4, says: .inverseMeters)
        #expect(DepthEncodingCheck.decide([i, i, m]) == .inverseMeters)
        #expect(DepthEncodingCheck.decide([i, m]) == nil && DepthEncodingCheck.decide([]) == nil)
        // Solo la pieza (nada detrás al alcance del sensor): decide el valor.
        for truth in [DepthEncoding.meters, .inverseMeters] {
            let s = Self.scene(truth)
            let alone = s.values.enumerated().map { i, v in s.inside(i % s.w, i / s.w) ? v : Float.nan }
            #expect(DepthEncodingCheck.vote(values: alone, width: s.w, height: s.h, inside: s.inside) == nil)
            #expect(DepthEncodingCheck.magnitudeVote(values: alone, width: s.w, height: s.h, inside: s.inside)?.says == truth)
        }
        // Pieza y fondo a la misma distancia: no vota.
        let flat = [Float](repeating: 0.5, count: 60 * 80)
        #expect(DepthEncodingCheck.vote(values: flat, width: 60, height: 80, inside: Self.scene(.meters).inside) == nil)
    }

    @Test func aSessionWithDisparityIsReadInMeters() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "enc-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        var m = SessionManifest(name: "frontal", captureMode: .heif48, depthSource: .truedepth)
        let folder = try SessionFolder.create(at: root, manifest: m)
        try FileManager.default.createDirectory(at: folder.depthDirectory, withIntermediateDirectories: true)
        let s = Self.scene(.inverseMeters)
        for i in 1...3 {
            var shot = ShotRecord(index: i, frameFile: "frames/\(SessionFolder.padded(i)).heic", sha256: "\(i)", byteCount: 1, ring: .low)
            shot.depthFile = SessionFolder.depthFileName(index: i)
            shot.depthSource = .truedepth
            try AuxiliaryImageIO.writeDepthTIFF(values: s.values, width: s.w, height: s.h, to: folder.resolve(shot.depthFile!))
            m.shots.append(shot)
        }
        // Sin máscaras vota el centro de la foto, donde se apunta a la pieza.
        let check = DepthEncodingCheck.trueDepthEncoding(folder: folder, manifest: m)
        #expect(check.encoding == .inverseMeters && check.votes.count == 3)
        let read = try AuxiliaryImageIO.readDepthMeters(from: folder.resolve(m.shots[0].depthFile!), encoding: check.encoding)
        #expect(abs(read.values[50 * s.w + 30] - 0.17) < 1e-5)
        // Las demás fuentes no se tocan.
        var lidar = m.shots[0]
        lidar.depthSource = .lidar
        #expect(DepthEncodingCheck.encoding(of: lidar, trueDepth: .inverseMeters) == .meters)
    }
}

@Suite("Gravedad de la cámara")
struct CameraGravityTests {
    @Test func frontCameraLooksThroughTheScreenSide() {
        var s = ShotRecord(index: 1, frameFile: "frames/0001.heic", sha256: "a", byteCount: 1, ring: .low)
        s.gravity = Vector3(x: -0.1, y: -0.94, z: 0.33) // escaneo TrueDepth real, frontal en picado
        #expect(s.cameraGravity == s.gravity) // trasera: los ejes del teléfono
        s.depthSource = .truedepth
        // La cámara mira hacia −z: en picado, la gravedad tiene componente hacia delante (z negativa).
        #expect(s.cameraGravity == Vector3(x: 0.1, y: -0.94, z: -0.33))
    }
}
