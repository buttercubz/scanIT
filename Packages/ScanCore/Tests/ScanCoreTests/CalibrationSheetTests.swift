import CoreGraphics
import Foundation
import simd
import Testing
@testable import ScanCore

@Suite("Calibration sheet with markers")
struct CalibrationSheetTests {
    // MARK: - Sheet and detection

    @Test func qrIsVersion1AndPayloadRoundTrips() throws {
        let modules = try #require(CalibrationSheet.qrModules(CalibrationSheet.payload(for: 3)))
        #expect(modules.count == 21 && modules[0].count == 21)
        #expect(CalibrationSheet.markerID(fromPayload: "SCANIT1:3") == 3)
        #expect(CalibrationSheet.markerID(fromPayload: "SCANIT1:42") == nil)
        #expect(CalibrationSheet.markerID(fromPayload: "https://example.com") == nil)
    }

    @Test(arguments: CalibrationSheet.Paper.allCases)
    func renderedSheetIsDetectedWithExactCenters(_ paper: CalibrationSheet.Paper) async throws {
        let ppm = 6.0
        let image = CalibrationSheet.renderImage(paper: paper, pixelsPerMM: ppm)
        let sightings = try await MarkerDetector.detect(in: image)
        #expect(sightings.map(\.id) == Array(0..<8))
        let size = paper.sizeMillimeters
        for s in sightings {
            let c = CalibrationSheet.markers[s.id].center
            // Image with the origin at the top left; the sheet has y pointing up.
            let expected = SIMD2((size.width / 2 + c.x) * ppm, (size.height / 2 - c.y) * ppm)
            // Vision's corners come at almost whole pixels: ≤ 2 px on a ~130 px QR. The reconstruction averages over dozens
            // of views.
            #expect(simd_distance(s.centerPoint, expected) < 2.5, "marker \(s.id)")
        }
    }

    @Test func pdfHasRealSizeAndScansBack() async throws {
        let url = try TestSupport.temporaryDirectory().appending(path: "sheet.pdf")
        try CalibrationSheet.writePDF(to: url, paper: .a4)
        let doc = try #require(CGPDFDocument(url as CFURL))
        let page = try #require(doc.page(at: 1))
        let box = page.getBoxRect(.mediaBox)
        #expect(abs(box.width - 595.28) < 0.1 && abs(box.height - 841.89) < 0.1) // A4 in points

        // Rasterize at 8 px/mm and measure the distance between markers 0 and 2 (156 mm).
        let ppm = 8.0
        let w = Int(210 * ppm), h = Int(297 * ppm)
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.scaleBy(x: CGFloat(w) / box.width, y: CGFloat(h) / box.height)
        ctx.drawPDFPage(page)
        let sightings = try await MarkerDetector.detect(in: ctx.makeImage()!)
        #expect(sightings.count == 8)
        let byID = Dictionary(uniqueKeysWithValues: sightings.map { ($0.id, $0.centerPoint) })
        let d = simd_distance(try #require(byID[0]), try #require(byID[2]))
        #expect(abs(d - 156 * ppm) < 2)
    }

    @Test func diagonalIntersectionIsExactUnderPerspective() throws {
        // 22 mm square seen at a steep downward angle: the crossing of the diagonals matches the projection of the center.
        func project(_ p: SIMD3<Double>) -> SIMD2<Double> {
            let r = simd_double3x3(simd_quatd(angle: 1.0, axis: simd_normalize(SIMD3(1, 0.3, 0))))
            let c = r * p + SIMD3(0.01, -0.02, 0.3)
            return SIMD2(2000 + 3000 * c.x / c.z, 1500 + 3000 * c.y / c.z)
        }
        let h = 0.011
        let corners = [SIMD3(-h, h, 0), SIMD3(h, h, 0), SIMD3(h, -h, 0), SIMD3(-h, -h, 0)].map(project)
        let center = try #require(MarkerDetector.diagonalIntersection(corners))
        #expect(simd_distance(center, project(.zero)) < 1e-9)
        let average = corners.reduce(.zero, +) / 4
        #expect(simd_distance(average, project(.zero)) > 0.5) // the average of the corners does drift
    }

    // MARK: - Estimator

    /// Synthetic scene: the sheet seen from cameras above it, in a model system with arbitrary scale, turn and translation.
    static func scene(trueFactor: Double, focal fn: Double = 0.78, noisePx: Double = 0.4, outliers: Int = 0,
                      printScale: SIMD2<Double> = [1, 1], views: Int = 36, displaced: [Int: SIMD3<Double>] = [:],
                      cornerNoisePx: Double? = nil, noise: Int = 0) -> [MarkerObservation] {
        var rng = TestNoise(noise)
        // model → sheet: sheet = R·(s·model) + t
        let r = simd_quatd(angle: 0.7, axis: simd_normalize(SIMD3(0.2, 1, 0.4)))
        let s = 1000 * trueFactor
        let t = SIMD3<Double>(12, -30, 5)
        func toModel(_ sheet: SIMD3<Double>) -> SIMD3<Double> { r.inverse.act(sheet - t) / s }
        let markers = CalibrationSheet.markers.map { ($0.id, SIMD3($0.center.x * printScale.x, $0.center.y * printScale.y, 0) + (displaced[$0.id] ?? .zero)) }
        let size = PixelSize(width: 3024, height: 4032)
        let f = fn * 4032, cx = 1512.0, cy = 2016.0
        var out: [MarkerObservation] = []
        for i in 0..<views {
            let az = Double(i) / Double(views) * 2 * .pi
            let el = [35.0, 50, 65][i % 3] * .pi / 180
            let eye = SIMD3(cos(el) * cos(az), cos(el) * sin(az), sin(el)) * 380 // mm, above the sheet
            let forward = simd_normalize(SIMD3<Double>(0, 0, 20) - eye)
            let right = simd_normalize(simd_cross(forward, SIMD3(0, 0, 1)))
            let up = simd_cross(right, forward)
            let camInSheet = simd_double3x3(columns: (right, up, -forward)) // openGL convention
            let camInModel = simd_double3x3(r.inverse) * camInSheet
            var centers: [Int: SIMD2<Double>] = [:], corners: [Int: [SIMD2<Double>]] = [:]
            func project(_ p: SIMD3<Double>) -> SIMD2<Double>? {
                let c = camInSheet.transpose * (p - eye)
                guard c.z < 0 else { return nil }
                let px = SIMD2(cx + f * c.x / -c.z, cy - f * c.y / -c.z)
                return px.x > 0 && px.y > 0 && px.x < 3024 && px.y < 4032 ? px : nil
            }
            let h = CalibrationSheet.markerSide / 2
            for (id, p) in markers.sorted(by: { $0.0 < $1.0 }) {
                guard var px = project(p) else { continue }
                if let cn = cornerNoisePx {
                    // Like Vision: corners with noise and the center, the crossing of their diagonals.
                    let offsets: [SIMD3<Double>] = [[-h * printScale.x, h * printScale.y, 0], [h * printScale.x, h * printScale.y, 0],
                                                    [h * printScale.x, -h * printScale.y, 0], [-h * printScale.x, -h * printScale.y, 0]]
                    let q = offsets.compactMap { project(p + $0) }.map {
                        $0 + SIMD2(Double.random(in: -cn...cn, using: &rng), Double.random(in: -cn...cn, using: &rng))
                    }
                    guard q.count == 4, let c = MarkerDetector.diagonalIntersection(q) else { continue }
                    corners[id] = q
                    centers[id] = c
                    continue
                }
                px += SIMD2(Double.random(in: -noisePx...noisePx, using: &rng), Double.random(in: -noisePx...noisePx, using: &rng))
                centers[id] = px
            }
            if i < outliers, let k = centers.keys.min() { centers[k]! += SIMD2(40, -25) }
            let q = simd_quatd(camInModel)
            let pose = CameraPose(translation: SIMD3<Float>(toModel(eye)),
                                  rotation: simd_quatf(ix: Float(q.imag.x), iy: Float(q.imag.y), iz: Float(q.imag.z), r: Float(q.real)))
            out.append(MarkerObservation(shotIndex: i + 1, pose: pose, imageSize: size, intrinsics: nil, centers: centers, corners: corners))
        }
        return out
    }

    @Test func recoversScaleFocalAndSheetPlaneWithoutIntrinsics() throws {
        let obs = Self.scene(trueFactor: 0.2063, outliers: 4)
        let result = try MarkerScaleEstimator.estimate(observations: obs, sheet: CalibrationSheetInfo(
            measuredHorizontalMillimeters: 140, measuredVerticalMillimeters: 140))
        let e = result.estimate
        #expect(abs(e.factor / 0.2063 - 1) < 0.001)
        #expect(abs(e.focalNormalized / 0.78 - 1) < 0.005) // the joint fit with the sheet pins down the focal length
        #expect(e.convention == .openGL)
        #expect(e.markersUsed == 8)
        #expect(e.residualRMSMillimeters < 0.3)
        #expect(e.focalSource == "estimated")
        // The sheet is at z = 0 with the cameras above.
        let fit = MarkerScaleEstimator.Similarity(rotation: e.rotation, scale: e.factor * 1000,
                                                  translation: SIMD3(e.sheetTranslationMillimeters[0], e.sheetTranslationMillimeters[1], e.sheetTranslationMillimeters[2]))
        for (_, p) in result.markerPositions { #expect(abs(fit.apply(p).z) < 0.5) }
        #expect(fit.apply(SIMD3<Double>(obs[0].pose.translation)).z > 100)
    }

    /// Check points: the scale computed without two opposite markers and measured with them.
    @Test func checkPointsMeasureTheRealScaleError() throws {
        let sheet = CalibrationSheetInfo(measuredHorizontalMillimeters: 140, measuredVerticalMillimeters: 140, method: .calipers)
        let good = try MarkerScaleEstimator.estimate(observations: Self.scene(trueFactor: 0.2063), sheet: sheet).estimate
        let checks = try #require(good.checks)
        #expect(checks.pairs == 4)
        #expect(checks.scaleRMS < 0.0015, "checked scale \(checks.scaleRMS)")
        #expect(checks.positionRMSMillimeters < 0.6)
        // Accuracy the app shows: the assumed one (±0.2% with the sheet measured) as long as the checked one is not worse.
        var m = SessionManifest(name: "sheet", captureMode: .heif48)
        m.markerScale = good
        #expect(abs((ScalePrecision.estimate(m)?.relative ?? 1) - 0.002) < 0.0005)

        // Sheet lifted 4 mm at one corner (it was not flat): the set-aside markers give it away.
        let bent = try MarkerScaleEstimator.estimate(observations: Self.scene(trueFactor: 0.2063, displaced: [4: [0, 0, 4]]), sheet: sheet).estimate
        let bentChecks = try #require(bent.checks)
        #expect(bentChecks.positionMaxMillimeters > 2 * checks.positionMaxMillimeters)
        #expect(bentChecks.positionMaxMillimeters > 1.0, "position \(bentChecks.positionMaxMillimeters)")

        // Printed at 98.5% × 99.2% and not measured: the check sees that the scale does not agree in all directions.
        let skew = try MarkerScaleEstimator.estimate(observations: Self.scene(trueFactor: 1.37, printScale: [0.985, 0.992]),
                                                     sheet: CalibrationSheetInfo()).estimate
        #expect((skew.checks?.scaleMax ?? 0) > 0.002)
    }

    @Test func cornersPinTheFocalAndTheScaleBetter() throws {
        // With the focal length unknown (iPhone without LiDAR), noisy corners like Vision's.
        let sheet = CalibrationSheetInfo(measuredHorizontalMillimeters: 140, measuredVerticalMillimeters: 140)
        var errors: [(Double, Double, Double, Double)] = []
        for k in 0..<8 {
            let obs = Self.scene(trueFactor: 0.2063, views: 24, cornerNoisePx: 2.5, noise: k)
            var off = MarkerScaleEstimator.Options()
            off.cornerWeight = 0
            let a = try MarkerScaleEstimator.estimate(observations: obs, sheet: sheet, options: off).estimate
            let b = try MarkerScaleEstimator.estimate(observations: obs, sheet: sheet).estimate
            errors.append((abs(a.factor / 0.2063 - 1), abs(b.factor / 0.2063 - 1), abs(a.focalNormalized / 0.78 - 1), abs(b.focalNormalized / 0.78 - 1)))
        }
        func rms(_ v: [Double]) -> Double { (v.map { $0 * $0 }.reduce(0, +) / Double(v.count)).squareRoot() }
        let scaleOff = rms(errors.map(\.0)), scaleOn = rms(errors.map(\.1)), focalOff = rms(errors.map(\.2)), focalOn = rms(errors.map(\.3))
        print(String(format: "CORNERS scale %.4f%% → %.4f%% · focal length %.4f%% → %.4f%%", scaleOff * 100, scaleOn * 100, focalOff * 100, focalOn * 100))
        #expect(scaleOn <= scaleOff * 1.05, "with corners the scale does not get worse")
        #expect(focalOn <= focalOff * 1.05)
    }

    @Test func correctsPrinterScaleAndFlagsAnisotropyWhenUnmeasured() throws {
        let printScale: SIMD2<Double> = [0.985, 0.992]
        let obs = Self.scene(trueFactor: 1.37, printScale: printScale)
        let measured = try MarkerScaleEstimator.estimate(observations: obs, sheet: CalibrationSheetInfo(
            measuredHorizontalMillimeters: 140 * printScale.x, measuredVerticalMillimeters: 140 * printScale.y)).estimate
        #expect(abs(measured.factor / 1.37 - 1) < 0.002)
        #expect(abs(measured.anisotropy ?? 1) < 0.002)

        let unmeasured = try MarkerScaleEstimator.estimate(observations: obs, sheet: CalibrationSheetInfo()).estimate
        #expect(abs(unmeasured.factor / 1.37 - 1) > 0.007) // without measuring the sheet the scale inherits the printer's error
        #expect(abs((unmeasured.anisotropy ?? 0) - (printScale.x / printScale.y - 1)) < 0.002)
    }

    @Test func usesLiDARIntrinsicsWhenAvailable() throws {
        var obs = Self.scene(trueFactor: 0.5, focal: 0.8)
        for i in obs.indices {
            obs[i].intrinsics = CameraIntrinsics(fx: 0.8 * 4032, fy: 0.8 * 4032, cx: 1512, cy: 2016,
                                                 referenceSize: .init(width: 3024, height: 4032)).scaled(to: .init(width: 756, height: 1008))
        }
        let e = try MarkerScaleEstimator.estimate(observations: obs, sheet: CalibrationSheetInfo()).estimate
        #expect(e.focalSource == "known")
        #expect(abs(e.focalNormalized - 0.8) < 1e-9)
        #expect(abs(e.factor / 0.5 - 1) < 0.002)
    }

    @Test func failsClearlyWithTooFewMarkers() {
        let obs = Self.scene(trueFactor: 1).map { o -> MarkerObservation in
            var o = o
            o.centers = o.centers.filter { $0.key < 2 }
            return o
        }
        #expect(throws: MarkerScaleEstimator.EstimationError.self) {
            try MarkerScaleEstimator.estimate(observations: obs, sheet: CalibrationSheetInfo())
        }
    }

    @Test func hornSimilarityAndJacobiAreExact() {
        let q = simd_quatd(angle: 2.1, axis: simd_normalize(SIMD3(1, -2, 0.5)))
        let pts: [Int: SIMD3<Double>] = [0: [0, 0, 0], 1: [1, 0, 0], 2: [0, 2, 0], 3: [1, 1, 0.5]]
        let sheetPts = pts.mapValues { p -> SIMD2<Double> in
            let x = q.act(3 * p) + SIMD3(5, 6, 0)
            return SIMD2(x.x, x.y)
        }
        // Non-coplanar points at z=0 cannot match exactly; a planar set is used:
        let planar = pts.mapValues { SIMD3($0.x, $0.y, 0) }
        let rot = simd_quatd(angle: 0.9, axis: [0, 0, 1])
        let sheet = planar.mapValues { p -> SIMD2<Double> in let x = rot.act(250 * p) + SIMD3(10, -4, 0); return SIMD2(x.x, x.y) }
        let fit = MarkerScaleEstimator.similarity(ids: [0, 1, 2, 3], model: planar, sheet: sheet)
        #expect(abs(fit.scale - 250) < 1e-6)
        for id in 0..<4 { #expect(fit.residual(id, planar, sheet) < 1e-6) }
        _ = sheetPts
        let (values, _) = MarkerScaleEstimator.jacobiEigen([[4, 1, 0, 0], [1, 3, 0, 0], [0, 0, 2, 0], [0, 0, 0, 1]])
        #expect(abs(values.max()! - (3.5 + sqrt(1.25))) < 1e-9)
    }

    @Test func manifestPrefersMarkersThenLiDARThenCaliper() {
        var m = SessionManifest(name: "x", captureMode: .heif48)
        m.calibration = ScaleCalibration(pointA: .init(x: 0, y: 0, z: 0), pointB: .init(x: 0.05, y: 0, z: 0), measuredMillimeters: 50.5, factor: 1.01)
        m.depthScale = DepthScaleEstimate(factor: 1.02, relativeMAD: 0, samplesUsed: 1, shotsUsed: 1,
                                          residualRMSMillimeters: 0, residualP90Millimeters: 0)
        #expect(m.effectiveScale.source == .lidar)
        m.markerScale = MarkerScaleEstimate(
            factor: 1.0, relativeMAD: 0, markersUsed: 8, sightingsUsed: 100, shotsUsed: 30, reprojectionRMSPixels: 0.5,
            residualRMSMillimeters: 0.1, residualMaxMillimeters: 0.2, anisotropy: 0, focalNormalized: 0.78, focalSource: "estimated",
            convention: .openGL, sheet: CalibrationSheetInfo(), sheetRotation: [0, 0, 0, 1], sheetTranslationMillimeters: [0, 0, 0],
            estimatedAt: Date())
        #expect(m.effectiveScale.source == .markers && m.effectiveScale.factor == 1.0)
        #expect(abs(m.scaleDiscrepancy! - 0.01 / 1.01) < 1e-12) // sheet vs calipers
        #expect(abs(m.scaleDifference(.lidar, .markers)! - 0.02) < 1e-12)
        m.preferredScaleSource = .caliper
        #expect(m.effectiveScale.factor == 1.01)
    }
}
