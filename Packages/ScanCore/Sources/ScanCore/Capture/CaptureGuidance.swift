import Foundation
import simd

/// Heading and elevation of the back camera from the CoreMotion attitude.
///
/// The `CMAttitude` Euler angles (`yaw`) are not used: with the iPhone upright, which is exactly how it is held for the low
/// ring, pitch is ±90° and yaw is undetermined (gimbal lock). Here the heading comes from projecting the optical axis and
/// the top edge of the phone onto the floor, which together always give a well-defined horizontal direction, whether the
/// camera looks at the horizon or steeply down.
public enum DeviceHeading {
    public struct Result: Sendable, Equatable {
        /// Heading in degrees [0, 360) on the horizontal plane, relative to the X axis of the reference frame.
        public var headingDegrees: Double
        /// Elevation of the optical axis above the horizon (negative = looking down).
        public var elevationDegrees: Double
    }

    /// - Parameters:
    ///   - rows: rows of `CMAttitude.rotationMatrix` ((m11, m12, m13), (m21, m22, m23), (m31, m32, m33)),
    ///     with a vertical-Z reference frame (`xArbitraryZVertical`).
    ///   - gravity: `CMDeviceMotion.gravity` in the device frame. Used for the elevation and to know
    ///     in which direction the matrix transforms (reference → device or the reverse) without depending on the convention.
    ///   - frontCamera: shooting with the front camera (TrueDepth), which looks out the screen side: without this,
    ///     with the screen toward the part the tilt would come out reversed (looking down would count as looking up).
    public static func compute(rows: (SIMD3<Double>, SIMD3<Double>, SIMD3<Double>), gravity: SIMD3<Double>,
                               frontCamera: Bool = false) -> Result? {
        let gLength = simd_length(gravity)
        guard gLength > 1e-6 else { return nil }
        let g = gravity / gLength
        // Gravity in the reference frame: (0, 0, −1). If the matrix goes reference → device, g = −(third column); if it
        // goes device → reference, g = −(third row).
        let column3 = SIMD3(rows.0.z, rows.1.z, rows.2.z)
        let row3 = rows.2
        let referenceToDevice = simd_dot(-column3, g) >= simd_dot(-row3, g)
        // Device Y (top edge) and Z (out of the screen) axes, in the reference frame.
        let top: SIMD3<Double>, screen: SIMD3<Double>
        if referenceToDevice {
            top = rows.1
            screen = rows.2
        } else {
            top = SIMD3(rows.0.y, rows.1.y, rows.2.y)
            screen = SIMD3(rows.0.z, rows.1.z, rows.2.z)
        }
        let camera = frontCamera ? screen : -screen // the back camera looks along −Z; the front one, along +Z
        let sinElevation = max(-1, min(1, camera.z))
        let cosElevation = (1 - sinElevation * sinElevation).squareRoot()
        // Looking down, the top edge points forward; looking up, backward.
        let forward = SIMD2(camera.x, camera.y) * cosElevation + SIMD2(top.x, top.y) * -sinElevation
        guard simd_length(forward) > 1e-6 else { return nil }
        var heading = atan2(forward.y, forward.x) * 180 / .pi
        if heading < 0 { heading += 360 }
        return Result(headingDegrees: heading >= 360 ? 0 : heading, elevationDegrees: asin(sinElevation) * 180 / .pi)
    }

    /// Heading difference `heading − reference` normalized to [0, 360).
    public static func relative(_ heading: Double, to reference: Double) -> Double {
        let d = (heading - reference).truncatingRemainder(dividingBy: 360)
        return d < 0 ? d + 360 : d
    }

    /// Sector from 0 to `count − 1` containing a relative heading.
    public static func sector(of relativeDegrees: Double, count: Int) -> Int {
        guard count > 0 else { return 0 }
        let step = 360.0 / Double(count)
        return min(count - 1, max(0, Int(relative(relativeDegrees, to: 0) / step)))
    }
}

/// Free shooting (manual mode with TrueDepth): no rings or sectors, each new photo has to look at the part from a direction
/// more than `minimumSeparationDegrees` from all the previous ones. You pass the phone around the part, pausing a moment at
/// each view, and it shoots on its own; holding still where there is already a photo does not repeat it.
public enum FreeViews {
    /// 20°: about 60 views cover the upper hemisphere, like the guided dome, with neighbors that overlap amply.
    public static let minimumSeparationDegrees = 20.0

    /// View direction (unit) for a relative heading and an elevation, in degrees.
    public static func direction(yawDegrees: Double, elevationDegrees: Double) -> SIMD3<Double> {
        let y = yawDegrees * .pi / 180, e = elevationDegrees * .pi / 180
        return SIMD3(cos(e) * cos(y), cos(e) * sin(y), sin(e))
    }

    /// Angle in degrees to the closest view; `nil` if there is none yet.
    public static func nearestSeparationDegrees(from d: SIMD3<Double>, to views: [SIMD3<Double>]) -> Double? {
        guard let best = views.map({ simd_dot($0, d) }).max() else { return nil }
        return acos(max(-1, min(1, best))) * 180 / .pi
    }

    /// Direction `d` has no photo yet: it is more than `minimumSeparationDegrees` from all of them.
    public static func isNew(_ d: SIMD3<Double>, among views: [SIMD3<Double>], minimumSeparationDegrees: Double = minimumSeparationDegrees) -> Bool {
        (nearestSeparationDegrees(from: d, to: views) ?? .infinity) >= minimumSeparationDegrees
    }
}

/// Automatic shutter: shoots only when the phone is still and the current direction has no photo yet. That way you go
/// around a ring without touching the screen (each tap moves the phone and is a source of blurry photos).
public struct AutoShutter: Sendable {
    public struct Configuration: Sendable, Equatable {
        /// Maximum angular speed (rad/s) to consider the phone still.
        public var maxRotationRate = 0.10
        /// Maximum user acceleration (g).
        public var maxAcceleration = 0.05
        /// Time it must have been still before shooting.
        public var steadySeconds = 0.35
        /// Minimum gap between automatic shots.
        public var minimumInterval = 1.0

        public init() {}

        /// Maximum rotation so that a photo with `exposureSeconds` exposure does not blur more than `blurPixels` pixels
        /// with the photo's focal length `focalPixels` (at 48 MP, 8 px equal 4 px at 12 MP). Between 0.04 and 0.10 rad/s.
        public mutating func limitMotionBlur(exposureSeconds: Double, focalPixels: Double, blurPixels: Double = 8) {
            guard exposureSeconds > 0, focalPixels > 0 else { return }
            maxRotationRate = min(0.10, max(0.04, blurPixels / (focalPixels * exposureSeconds)))
        }

        /// Free shooting (TrueDepth): the phone is held the other way round and without seeing the screen, and with the
        /// normal limit (≈ 4°/s for 0.35 s at 1/24 s) it took 13 to 60 s per photo. Here only sharpness rules: the rotation
        /// that leaves the photo with less than `blurPixels` of shake, up to 0.25 rad/s, with a shorter steady time and
        /// somewhat more acceleration. With no known exposure (before the first photo), 0.15 rad/s.
        public static func free(exposureSeconds: Double = 0, focalPixels: Double = 0, blurPixels: Double = 8) -> Configuration {
            var c = Configuration()
            c.maxAcceleration = 0.10
            c.steadySeconds = 0.2
            c.minimumInterval = 0.8
            c.maxRotationRate = exposureSeconds > 0 && focalPixels > 0
                ? min(0.25, max(0.04, blurPixels / (focalPixels * exposureSeconds))) : 0.15
            return c
        }
    }

    public struct Input: Sendable {
        public var time: TimeInterval
        public var rotationRate: Double
        public var acceleration: Double
        /// Current sector of the ring; `nil` if there is no reference heading yet.
        public var sector: Int?
        public var sectorCovered: Bool
        /// A capture is in progress or the camera is not ready.
        public var busy: Bool

        public init(time: TimeInterval, rotationRate: Double, acceleration: Double, sector: Int?, sectorCovered: Bool, busy: Bool) {
            self.time = time
            self.rotationRate = rotationRate
            self.acceleration = acceleration
            self.sector = sector
            self.sectorCovered = sectorCovered
            self.busy = busy
        }
    }

    public var configuration: Configuration
    private var steadySince: TimeInterval?
    private var lastFire: TimeInterval?
    /// Sector of the last shot: avoids repeating it while the photo does not yet appear in the manifest.
    private var lastFiredSector: Int?

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
    }

    /// Fraction (0…1) of the wait time already elapsed; useful to draw a progress ring.
    public func steadiness(at time: TimeInterval) -> Double {
        guard let steadySince else { return 0 }
        return max(0, min(1, (time - steadySince) / configuration.steadySeconds))
    }

    /// Returns `true` when it is time to shoot.
    public mutating func update(_ input: Input) -> Bool {
        let steady = input.rotationRate <= configuration.maxRotationRate && input.acceleration <= configuration.maxAcceleration
        if !steady || input.busy {
            steadySince = nil
            return false
        }
        if steadySince == nil { steadySince = input.time }
        if input.sector != lastFiredSector { lastFiredSector = nil }
        guard let sector = input.sector, !input.sectorCovered, lastFiredSector != sector,
              input.time - (steadySince ?? input.time) >= configuration.steadySeconds,
              input.time - (lastFire ?? -.infinity) >= configuration.minimumInterval else { return false }
        lastFire = input.time
        lastFiredSector = sector
        steadySince = nil
        return true
    }

    /// Forgets the last shot sector (e.g. if the photo was discarded as blurry and has to be retaken).
    public mutating func allowRetry() { lastFiredSector = nil }
}


/// Ring according to the phone's tilt in manual mode, with hysteresis: the marked ring matches what is really being
/// photographed without having to change it by hand, and it does not flicker at the boundary between two. It only moves
/// between low, 45° and top; "flipped" and "detail" are chosen by the user.
public struct RingFollower: Sendable {
    /// Tilt limits (degrees below the horizon, camera looking down is negative).
    public static let lowMidBoundary = -22.0
    public static let midHighBoundary = -57.0
    public var hysteresisDegrees = 5.0
    /// Time the new tilt must be held before switching.
    public var holdSeconds = 0.8

    private var candidate: CaptureRing?
    private var candidateSince: TimeInterval?

    public init() {}

    /// Nominal ring for a tilt, without hysteresis.
    public static func ring(forElevation e: Double) -> CaptureRing {
        e > lowMidBoundary ? .low : e > midHighBoundary ? .mid : .high
    }

    /// Returns the ring to switch to, or `nil` if it stays on `current`.
    public mutating func update(elevation e: Double, time: TimeInterval, current: CaptureRing) -> CaptureRing? {
        guard [.low, .mid, .high].contains(current) else { candidate = nil; return nil }
        // To leave the current ring the limit must be crossed with some margin.
        let h = hysteresisDegrees
        let target: CaptureRing
        switch current {
        case .low: target = e < Self.lowMidBoundary - h ? Self.ring(forElevation: e + h) : .low
        case .mid: target = e > Self.lowMidBoundary + h ? .low : e < Self.midHighBoundary - h ? .high : .mid
        default: target = e > Self.midHighBoundary + h ? Self.ring(forElevation: e - h) : .high
        }
        guard target != current else { candidate = nil; candidateSince = nil; return nil }
        if candidate != target { candidate = target; candidateSince = time }
        guard let since = candidateSince, time - since >= holdSeconds else { return nil }
        candidate = nil
        candidateSince = nil
        return target
    }
}
