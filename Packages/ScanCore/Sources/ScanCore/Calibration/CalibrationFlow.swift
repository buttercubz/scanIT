import CoreGraphics
import Foundation

// MARK: - Print check

/// How well the printer printed the sheet, based on A–B and C–D measured with calipers (nominal 140 mm).
public enum SheetPrintCheck: Sendable, Equatable {
    /// Less than 0.5% deviation.
    case exact(deviation: Double)
    /// Up to 2%: normal for home printers; the measurements correct it.
    case normal(deviation: Double)
    /// More than 2%: not printed at 100% (signed: −0.08 = 8% smaller). It is still usable if the measurement is real.
    case suspicious(deviation: Double)
    /// Impossible measurement (mistyped, cm instead of mm…).
    case invalid(String)

    public var isUsable: Bool {
        if case .invalid = self { return false }
        return true
    }

    public var message: String {
        switch self {
        case .exact(let d):
            "Almost exact print (\(ScalePrecision.percent(d)) deviation)."
        case .normal(let d):
            "Your printer is off by \(ScalePrecision.percent(d)): that is normal and your measurements correct it."
        case .suspicious(let d):
            "The sheet came out \(ScalePrecision.percent(abs(d))) \(d < 0 ? "smaller" : "larger") (the printer fitted it to the page). It works all the same if this is what a ruler says: there is no need to reprint it."
        case .invalid(let m): m
        }
    }
}

extension CalibrationSheetInfo {
    /// `nil` if either of the two measurements is missing.
    public var printCheck: SheetPrintCheck? {
        guard isMeasured else { return nil }
        do { try validate() } catch { return .invalid(error.localizedDescription) }
        let d = maxDeviation ?? 0
        if d < 0.005 { return .exact(deviation: d) }
        if d <= 0.02 { return .normal(deviation: d) }
        return .suspicious(deviation: printedScale < 1 ? -d : d)
    }
}

extension SheetPlacement {
    /// How much the sheet (and the part on top of it) turned between two placements, as a change in `CaptureDome` heading
    /// (degrees, in (−180, 180]; + = like the heading, counterclockwise seen from above).
    public func turnDegrees(since earlier: SheetPlacement) -> Double {
        CaptureDome.signedAzimuthDelta(from: 0, to: -(rotation - earlier.rotation) * 180 / .pi)
    }
}

extension CalibrationSheet {
    /// A point on the sheet (mm, origin at the center, Y up) in normalized coordinates of the sheet image (origin at the
    /// top left), to draw A, B, C and D on top.
    public static func normalizedPoint(_ p: SIMD2<Double>, paper: Paper) -> CGPoint {
        let size = paper.sizeMillimeters
        return CGPoint(x: (size.width / 2 + p.x) / size.width, y: (size.height / 2 - p.y) / size.height)
    }

    /// There is a sheet in view: one of its markers is enough (no other QR carries its `SCANIT1:` code). Up close, with the
    /// part filling the image, often only one is seen whole.
    public static func isDetected(markerIDs: some Sequence<Int>) -> Bool {
        markerIDs.contains { id in markers.contains { $0.id == id } }
    }
}

// MARK: - Scale accuracy

/// The accuracy to expect from the scale the STL is exported with, depending on where it came from.
///
/// These are typical uncertainties (not guarantees): the sheet measured with calipers ±0.2%, with a ruler ±0.5%, calculated by
/// the app ±1.5% (`SheetMeasureMethod`); unmeasured, however far off the printer is (±1.2%); LiDAR ±0.5%; ARKit ±1.5% (the IMU); calipers on two points of the model ±0.5 mm over what was
/// measured. Whatever the calculation itself reports about its spread is added.
public struct ScalePrecision: Sendable, Equatable {
    public var source: ScaleSource
    /// Relative uncertainty (0.002 = 0.2%).
    public var relative: Double
    /// Where it comes from, in one line.
    public var basis: String
    /// Largest difference from another available source (0.01 = 1%).
    public var disagreement: Double?
    /// The other source differs by more than both uncertainties explain (above 2σ combined).
    public var sourcesDisagree: Bool

    /// Expected error in millimeters over a length.
    public func millimeters(over length: Double) -> Double { length * relative }

    /// "±0.2% · ±0.2 mm over 109 mm".
    public func describe(longestSide: Double?) -> String {
        let pct = Self.percent(relative)
        guard let longestSide, longestSide > 0 else { return "±\(pct)" }
        return "±\(pct) · ±\(Self.mm(millimeters(over: longestSide))) over \(Self.mm(longestSide, decimals: 0))"
    }

    public static func estimate(_ m: SessionManifest) -> ScalePrecision? {
        let source = m.effectiveScale.source
        guard let (relative, basis) = uncertainty(of: source, in: m) else { return nil }
        let effective = m.effectiveScale.factor
        var disagreement: Double?
        var disagree = false
        for other in m.availableScales where other.source != source && other.factor > 0 {
            let difference = abs(other.factor / effective - 1)
            disagreement = max(disagreement ?? 0, difference)
            // ARKit (±1.5%) against the sheet (±0.2%) can differ by 1.2% with nothing wrong; by 4% it cannot.
            let otherRelative = uncertainty(of: other.source, in: m)?.relative ?? 0.015
            if difference > 2 * (relative * relative + otherRelative * otherRelative).squareRoot() { disagree = true }
        }
        return ScalePrecision(source: source, relative: relative, basis: basis, disagreement: disagreement, sourcesDisagree: disagree)
    }

    /// How far two sources can differ with nothing wrong: 2σ of the two together (ARKit ±1.5% and the sheet ±0.2% can
    /// differ by 3%; the sheet and LiDAR, by 1.1%).
    public static func expectedDifference(_ a: ScaleSource, _ b: ScaleSource, in m: SessionManifest) -> Double? {
        guard let ra = uncertainty(of: a, in: m)?.relative, let rb = uncertainty(of: b, in: m)?.relative else { return nil }
        return 2 * (ra * ra + rb * rb).squareRoot()
    }

    /// Typical relative uncertainty of a scale source and what it is based on.
    public static func uncertainty(of source: ScaleSource, in m: SessionManifest) -> (relative: Double, basis: String)? {
        switch source {
        case .none:
            return nil
        case .markers:
            guard let e = m.markerScale else { return nil }
            // What the calculation used, not what is in the session now: measuring the sheet afterwards does not improve a
            // scale already computed.
            let measured = e.sheet.isMeasured
            let base = e.sheet.relativeUncertainty
            let how = switch e.sheet.method {
            case _ where !measured: "Calibration sheet not measured (100% printing is assumed)"
            case .calipers?: "Calibration sheet measured with calipers"
            case .estimated?: "Size of the sheet calculated by the app, not measured"
            case .ruler?, nil: "Calibration sheet measured with a ruler"
            }
            let claimed = (base * base + e.relativeMAD * e.relativeMAD).squareRoot()
            // Checked with held-out markers: if the measured error is larger than the assumed one, the measured one wins.
            if let checks = e.checks, checks.scaleRMS > claimed {
                return (checks.scaleRMS, how + String(format: "; checked with %d pair(s) of held-out markers", checks.pairs))
            }
            return (claimed, how
                    + (e.checks.map { String(format: "; checked with %d pair(s) of held-out markers (±%.2f%%)", $0.pairs, $0.scaleRMS * 100) } ?? ""))
        case .lidar:
            let sources = m.depthSourcesUsed.filter(\.isMetric)
            let name = sources == [.truedepth] ? "TrueDepth depth (infrared, front camera)"
                : sources.contains(.truedepth) ? "LiDAR and TrueDepth depth" : "LiDAR depth"
            return (max(0.005, m.depthScale?.relativeMAD ?? 0.005), name)
        case .caliper:
            guard let c = m.calibration, c.measuredMillimeters > 0 else { return nil }
            return (max(0.002, 0.5 / c.measuredMillimeters), "Calipers between two points (\(mm(c.measuredMillimeters, decimals: 1)))")
        case .arkit:
            return (max(0.015, m.arkitScale?.relativeMAD ?? 0.015), "ARKit trajectory (iPhone IMU)")
        }
    }

    public static func percent(_ r: Double) -> String {
        String(format: "%.1f%%", r * 100)
    }

    public static func mm(_ v: Double, decimals: Int? = nil) -> String {
        let d = decimals ?? (v < 1 ? 2 : 1)
        return String(format: "%.\(d)f mm", v)
    }
}

// MARK: - Where the sheet is (iPhone, before starting)

/// The sheet on the table, in the ARKit world: its center (where the part goes) and the table height.
public struct SheetPlacement: Sendable, Equatable {
    /// Center of the sheet (m, ARKit world; y = table height).
    public var center: SIMD3<Double>
    public var tableHeight: Double
    /// Turn of the sheet around the vertical (rad).
    public var rotation: Double
    /// Mean error of the markers against the placed sheet (m).
    public var residual: Double
}

extension CalibrationSheet {
    /// Places the sheet from where its markers landed in the world (rays against the table). With the sheet lying flat
    /// (sheet z = world vertical) only the turn has to be found: sheet x → (cos θ, 0, sin θ) and sheet y → (sin θ, 0, −cos
    /// θ). Two markers are needed; `nil` if they do not add up (rays that did not hit the table, bent sheet).
    public static func place(markers world: [Int: SIMD3<Double>], maxResidual: Double = 0.015) -> SheetPlacement? {
        let pairs = world.compactMap { id, w in markers.first { $0.id == id }.map { (sheet: $0.center / 1000, world: w) } }
        guard pairs.count >= 2 else { return nil }
        let sMean = pairs.map(\.sheet).reduce(.zero, +) / Double(pairs.count)
        let wMean = pairs.map(\.world).reduce(.zero, +) / Double(pairs.count)
        var a = 0.0, b = 0.0
        for p in pairs {
            let d = p.sheet - sMean, w = p.world - wMean
            a += w.x * d.x - w.z * d.y
            b += w.x * d.y + w.z * d.x
        }
        let theta = atan2(b, a)
        func toWorld(_ v: SIMD2<Double>) -> SIMD3<Double> {
            SIMD3(v.x * cos(theta) + v.y * sin(theta), 0, v.x * sin(theta) - v.y * cos(theta))
        }
        var center = wMean - toWorld(sMean)
        let heights = pairs.map(\.world.y).sorted()
        let table = heights[heights.count / 2]
        center.y = table
        let residual = pairs.map { p in
            let e = (center + toWorld(p.sheet)) - p.world
            return SIMD2(e.x, e.z).length
        }.reduce(0, +) / Double(pairs.count)
        guard residual <= maxResidual else { return nil }
        return SheetPlacement(center: center, tableHeight: table, rotation: theta, residual: residual)
    }

    /// Places the sheet from how far apart its codes are seen, without anyone saying where the table is: ARKit knows which way is
    /// down, so the size of the sheet gives the height of the camera above it. In a scan on a glossy black table, which ARKit does
    /// not see, three photos agreed to the millimeter while the app had taken another surface 44 cm lower for the table.
    /// - Parameters:
    ///   - directions: from the camera toward points of the sheet (world, y up).
    ///   - points: where those points are on the sheet (mm, y up, origin at its center).
    public static func place(from origin: SIMD3<Double>, directions: [SIMD3<Double>], points: [SIMD2<Double>]) -> SheetPlacement? {
        // On a plane one meter below the camera; from there everything grows with the height.
        let pairs = zip(directions, points).filter { $0.0.y < -0.02 }.map { d, p in (seen: SIMD2(d.x, -d.z) / -d.y, sheet: p / 1000) }
        guard pairs.count >= 4 else { return nil }
        let n = Double(pairs.count), seenMean = pairs.map(\.seen).reduce(.zero, +) / n, sheetMean = pairs.map(\.sheet).reduce(.zero, +) / n
        var dot = 0.0, cross = 0.0, spread = 0.0
        for p in pairs {
            let s = p.sheet - sheetMean, v = p.seen - seenMean
            dot += s.x * v.x + s.y * v.y
            cross += s.x * v.y - s.y * v.x
            spread += s.x * s.x + s.y * s.y
        }
        let growth = (dot * dot + cross * cross).squareRoot() / max(spread, 1e-12)
        guard growth > 0.05, growth < 100 else { return nil }
        let height = 1 / growth, angle = atan2(cross, dot)
        func toWorld(_ v: SIMD2<Double>) -> SIMD2<Double> { SIMD2(v.x * cos(angle) - v.y * sin(angle), v.x * sin(angle) + v.y * cos(angle)) }
        let middle = seenMean * height - toWorld(sheetMean)
        let residual = pairs.map { (middle + toWorld($0.sheet) - $0.seen * height).length }.reduce(0, +) / n
        // 3% of the distance: a bent sheet or a misread code.
        guard residual <= 0.03 * height else { return nil }
        let table = origin.y - height
        return SheetPlacement(center: SIMD3(origin.x + middle.x, table, origin.z - middle.y), tableHeight: table, rotation: -angle, residual: residual)
    }

    /// Which of the two to believe. If they more or less agree, the plane of ARKit: the sheet may be printed at another size. If they
    /// do not, that plane is not the table.
    public static func best(plane: SheetPlacement?, size: SheetPlacement?, cameraHeight y: Double) -> SheetPlacement? {
        guard let size else { return plane }
        guard let plane, abs((y - plane.tableHeight) / (y - size.tableHeight) - 1) < 0.15 else { return size }
        return plane
    }
}

private extension SIMD2 where Scalar == Double {
    var length: Double { (x * x + y * y).squareRoot() }
}

