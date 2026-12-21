import Foundation
import simd

// MARK: - Dome of points

/// Height of a dome ring.
public enum DomeBand: Int, Codable, Sendable, CaseIterable, Comparable {
    case low = 0, mid, high

    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }

    public var displayName: String {
        switch self {
        case .low: "Low"
        case .mid: "Middle"
        case .high: "High"
        }
    }

    /// Equivalent ring in the manifest (used by the Mac's coverage and curation).
    public func ring(flipped: Bool) -> CaptureRing {
        if flipped { return .flipped }
        switch self {
        case .low: return .low
        case .mid: return .mid
        case .high: return .high
        }
    }
}

/// A dome viewpoint: where the part has to be photographed from.
public struct DomeTarget: Codable, Sendable, Equatable, Identifiable, Hashable {
    public var id: Int
    public var band: DomeBand
    /// Heading around the part, [0, 360). Grows toward the right of someone looking at the part.
    public var azimuthDegrees: Double
    /// Height of the viewpoint above the horizon of the part's center.
    public var elevationDegrees: Double
}

/// Direction from the part's center to the camera.
public struct ViewDirection: Sendable, Equatable {
    public var azimuthDegrees: Double
    public var elevationDegrees: Double
    /// Camera–center distance (m).
    public var distance: Double
}

/// Dome of viewpoints around the part, like the points of a photo sphere but looking inward.
///
/// Normal: 24 points at 18°, 24 at 38° and 12 at 62° (60 photos). Flipped part: 16 at 12° and 12 at 40° (28 photos), for
/// the base. With 15° between neighbors on the same ring, each photo overlaps amply with the ones beside it.
public struct CaptureDome: Sendable, Equatable {
    public let flipped: Bool
    public let targets: [DomeTarget]

    public static func standard(flipped: Bool = false) -> CaptureDome {
        let layout: [(DomeBand, Double, Int)] = flipped
            ? [(.low, 12, 16), (.mid, 40, 12)]
            // The low ring at 18° (previously 10°: the phone almost level with the table forced people to crouch); it still
            // sees the whole sides, and the base is photographed by flipping the part.
            : [(.low, 18, 24), (.mid, 38, 24), (.high, 62, 12)]
        var targets: [DomeTarget] = []
        for (band, elevation, count) in layout {
            // Alternate rings are offset by half a step: the gaps of one are covered by the next.
            let offset = band == .mid ? 180.0 / Double(count) : 0
            for k in 0..<count {
                targets.append(DomeTarget(id: targets.count, band: band,
                                          azimuthDegrees: (Double(k) * 360 / Double(count) + offset).truncatingRemainder(dividingBy: 360),
                                          elevationDegrees: elevation))
            }
        }
        return CaptureDome(flipped: flipped, targets: targets)
    }

    /// By id (not by position: in a turned or partial dome the ids are those of the full dome).
    public func target(_ id: Int) -> DomeTarget? { targets.first { $0.id == id } }

    /// A dome with only some points, turned in heading: what is left of a pass after turning the part (half turn = 180°) to
    /// photograph it from the same spot. The ids are still those of the full dome (they used to be renumbered and the
    /// viewers painted each photo at a different point).
    public func rotated(keeping ids: [Int], byDegrees degrees: Double) -> CaptureDome {
        let kept = ids.compactMap(target).sorted { ($0.elevationDegrees, $0.azimuthDegrees) < ($1.elevationDegrees, $1.azimuthDegrees) }
        return CaptureDome(flipped: flipped, targets: kept.map { t in
            DomeTarget(id: t.id, band: t.band, azimuthDegrees: Self.wrap(t.azimuthDegrees + degrees), elevationDegrees: t.elevationDegrees)
        })
    }

    static func wrap(_ a: Double) -> Double {
        let r = a.truncatingRemainder(dividingBy: 360)
        return r < 0 ? r + 360 : r
    }

    // MARK: Capturing without going around the part (turning it in place)

    /// How far the part can be circled where it is (a desk against the wall, a table in a corner…). What cannot be reached
    /// is photographed by turning the part on the table between passes, from the same spot.
    public enum Reach: String, Codable, Sendable, CaseIterable {
        /// You can go all the way around: a single pass.
        case full
        /// Half turn: two turns of 180°.
        case half
        /// Front only: three turns of 120°.
        case front

        public var displayName: String {
            switch self {
            case .full: "Full turn"
            case .half: "Half turn"
            case .front: "Front only"
            }
        }

        /// How much the part is turned between passes.
        public var stepDegrees: Double {
            switch self {
            case .full: 360
            case .half: 180
            case .front: 120
            }
        }

        /// Arc of headings photographed in each pass: the turn plus 30° of overlap (the part is never turned exactly).
        public var arcDegrees: Double { self == .full ? 360 : stepDegrees + 30 }
    }

    /// The pending points that, with the part turned `partRotation` degrees from the first pass, fall in the reachable arc
    /// (centered on the heading `userAzimuth` photographed from, in the ARKit world). They are returned in world headings
    /// and with the ids of the full dome (the part's): that way it is known what is missing of the whole part.
    public func reachable(userAzimuth: Double, partRotation: Double, arcDegrees: Double, excluding done: Set<Int>) -> CaptureDome {
        let half = arcDegrees / 2
        return CaptureDome(flipped: flipped, targets: targets.compactMap { t in
            guard !done.contains(t.id) else { return nil }
            let world = Self.wrap(t.azimuthDegrees + partRotation)
            guard arcDegrees >= 360 || abs(Self.signedAzimuthDelta(from: userAzimuth, to: world)) <= half else { return nil }
            return DomeTarget(id: t.id, band: t.band, azimuthDegrees: world, elevationDegrees: t.elevationDegrees)
        })
    }

    public func targets(in band: DomeBand) -> [DomeTarget] { targets.filter { $0.band == band } }

    public var bands: [DomeBand] { DomeBand.allCases.filter { b in targets.contains { $0.band == b } } }

    /// Band whose ring is closest to an elevation.
    public func band(nearestTo elevation: Double) -> DomeBand {
        bands.min { a, b in
            abs((targets(in: a).first?.elevationDegrees ?? 0) - elevation) < abs((targets(in: b).first?.elevationDegrees ?? 0) - elevation)
        } ?? .low
    }

    // MARK: Geometry

    public static func direction(camera: SIMD3<Double>, center: SIMD3<Double>) -> ViewDirection {
        let d = camera - center
        let horizontal = (d.x * d.x + d.z * d.z).squareRoot()
        var azimuth = atan2(d.x, d.z) * 180 / .pi
        if azimuth < 0 { azimuth += 360 }
        return ViewDirection(azimuthDegrees: azimuth, elevationDegrees: atan2(d.y, horizontal) * 180 / .pi, distance: simd_length(d))
    }

    /// Angle between two directions (great circle), in degrees.
    public static func angularDistance(_ az1: Double, _ el1: Double, _ az2: Double, _ el2: Double) -> Double {
        let r = Double.pi / 180
        let dLat = (el2 - el1) * r, dLon = (az2 - az1) * r
        let a = sin(dLat / 2) * sin(dLat / 2) + cos(el1 * r) * cos(el2 * r) * sin(dLon / 2) * sin(dLon / 2)
        return 2 * atan2(a.squareRoot(), (1 - a).squareRoot()) / r
    }

    /// Signed heading difference, in (−180, 180]: positive = the target is to the right.
    public static func signedAzimuthDelta(from a: Double, to b: Double) -> Double {
        var d = (b - a).truncatingRemainder(dividingBy: 360)
        if d > 180 { d -= 360 }
        if d <= -180 { d += 360 }
        return d
    }

    /// Pending point closest to a direction.
    public func nearest(to view: ViewDirection, excluding captured: Set<Int>) -> (target: DomeTarget, degrees: Double)? {
        targets.lazy.filter { !captured.contains($0.id) }
            .map { ($0, Self.angularDistance(view.azimuthDegrees, view.elevationDegrees, $0.azimuthDegrees, $0.elevationDegrees)) }
            .min { $0.1 < $1.1 }
    }

    /// Next suggested point: the closest in heading within the ring you are already on; if that ring is complete, the
    /// lowest pending ring (bottom to top, the way you go around a part).
    public func next(from view: ViewDirection, excluding captured: Set<Int>) -> DomeTarget? {
        let pending = targets.filter { !captured.contains($0.id) }
        guard !pending.isEmpty else { return nil }
        let currentBand = band(nearestTo: view.elevationDegrees)
        let inBand = pending.filter { $0.band == currentBand }
        let pool = inBand.isEmpty ? pending.filter { $0.band == pending.map(\.band).min()! } : inBand
        return pool.min {
            abs(Self.signedAzimuthDelta(from: view.azimuthDegrees, to: $0.azimuthDegrees))
                < abs(Self.signedAzimuthDelta(from: view.azimuthDegrees, to: $1.azimuthDegrees))
        }
    }

    public func progress(captured: Set<Int>) -> Double {
        targets.isEmpty ? 1 : Double(targets.filter { captured.contains($0.id) }.count) / Double(targets.count)
    }

    public func progress(of band: DomeBand, captured: Set<Int>) -> (done: Int, total: Int) {
        let t = targets(in: band)
        return (t.filter { captured.contains($0.id) }.count, t.count)
    }
}

// MARK: - Guided shutter

/// Decides when to shoot automatically in guided capture and what to tell the user in the meantime.
///
/// It shoots when the camera is over a pending dome point, the part is in the center of the image, the distance is the
/// usual one and the phone has been still for a moment. It does not touch the camera: it receives poses and returns
/// decisions (testable without a device).
public struct GuidedShutter: Sendable {
    public struct Configuration: Sendable, Equatable {
        /// Angular radius of each dome point (points are 15° apart on the rings: 11° lets you hit them without a surgeon's
        /// precision and each point still gets its own photo).
        public var captureRadiusDegrees = 11.0
        /// How far the part can stray from the center of the image.
        public var maxAimErrorDegrees = 14.0
        /// Required stillness, as image speed (°/s): the phone's rotation plus its displacement seen from the part (moving
        /// 1 cm/s at 30 cm equals turning ~1.9°/s). `limitMotionBlur` adjusts it to the exposure.
        public var maxImageMotion = 22.0
        /// Stillness before shooting. The sharpness of each photo is checked afterwards (a blurry one is retaken), so there
        /// is no need to wait that long.
        public var steadySeconds = 0.15
        /// Speed is measured against the frames from `motionBaseline`…`motionWindow` s ago and the median is taken: a real
        /// movement shows up in all the pairs and the jitter of the ARKit pose does not block shooting.
        public var minimumInterval = 0.6
        /// Accepted distance relative to that of the first photo. It used to be 0.6–1.7: in real captures the focal length
        /// ARKit reports changed by 3% between the closest and the farthest photo (on refocusing, the lens "breathes": −1%
        /// every 10 cm at 20–45 cm), fifteen times the accuracy of the sheet. With 0.8–1.25 it stays at ~1.2–1.6%.
        public var distanceRange = 0.8...1.25
        /// Good distance for the size of the part (m): the first photo is requested near it (after that, that photo's
        /// distance rules). `nil` = any.
        public var preferredDistance: Double?
        /// Any closer and the iPhone does not focus (m).
        public var minimumDistance: Double?
        public var motionWindow = 0.3
        public var motionBaseline = 0.1

        public init() {}

        /// Maximum image speed so that a photo with `exposureSeconds` exposure does not blur more than `blurPixels` pixels
        /// (with the photo's focal length `focalPixels`). Between 6 and 22°/s: below that, there would be no way to shoot
        /// handheld; above it, it is more than enough.
        public mutating func limitMotionBlur(exposureSeconds: Double, focalPixels: Double, blurPixels: Double = 4) {
            guard exposureSeconds > 0, focalPixels > 0 else { return }
            let degreesPerSecond = blurPixels / (focalPixels * exposureSeconds) * 180 / .pi
            maxImageMotion = min(22, max(6, degreesPerSecond))
        }
    }

    public struct Frame: Sendable, Equatable {
        public var time: TimeInterval
        public var cameraPosition: SIMD3<Double>
        /// Unit optical axis.
        public var cameraForward: SIMD3<Double>
        public var trackingNormal: Bool
        /// A photo is in progress or the camera is not ready.
        public var busy: Bool

        public init(time: TimeInterval, cameraPosition: SIMD3<Double>, cameraForward: SIMD3<Double>, trackingNormal: Bool = true,
                    busy: Bool = false) {
            self.time = time
            self.cameraPosition = cameraPosition
            self.cameraForward = cameraForward
            self.trackingNormal = trackingNormal
            self.busy = busy
        }
    }

    public enum Hint: Sendable, Equatable {
        case trackingLimited
        case aimAtObject
        case moveCloser
        case moveFarther
        /// Closer than the camera can focus.
        case tooCloseToFocus
        case slowDown
        /// Over a point: it still needs to hold still (progress 0…1).
        case holdSteady(Double)
        /// Toward the next point: heading (+ = move around to the right) and height (+ = move up), in degrees.
        case move(horizontal: Double, vertical: Double)
        case complete
    }

    public struct Decision: Sendable, Equatable {
        /// Point to photograph right now (shoots).
        public var fire: DomeTarget?
        public var hint: Hint
        public var next: DomeTarget?
        public var view: ViewDirection
        /// Angle between the optical axis and the direction to the part.
        public var aimErrorDegrees: Double
    }

    public var configuration: Configuration
    public let dome: CaptureDome
    public var center: SIMD3<Double>
    public private(set) var captured: Set<Int> = []
    /// Distance of the first photo: the rest are asked to be similar so the part comes out the same size.
    public private(set) var referenceDistance: Double?

    /// Recent frames (last ~0.35 s) to measure speed.
    private var history: [Frame] = []
    /// Image speed (°/s) in the last window.
    public private(set) var imageMotion = 0.0
    private var steadySince: TimeInterval?
    private var lastFire: TimeInterval = -.infinity

    /// `referenceDistance`: that of the previous passes (turning or flipping the part), so that all the photos in the
    /// session are taken at the same distance and with the same focus.
    public init(dome: CaptureDome, center: SIMD3<Double>, captured: Set<Int> = [], configuration: Configuration = .init(),
                referenceDistance: Double? = nil) {
        self.dome = dome
        self.center = center
        self.captured = captured
        self.configuration = configuration
        self.referenceDistance = referenceDistance
    }

    /// Points that cannot be reached (part against the wall, no room to go around it): they are not requested. If you pass
    /// over them anyway, they are photographed all the same.
    public private(set) var skipped: Set<Int> = []

    public var isComplete: Bool { dome.targets.allSatisfy { captured.contains($0.id) || skipped.contains($0.id) } }

    /// What is really pending (neither photographed nor skipped).
    public var pending: [DomeTarget] { dome.targets.filter { !captured.contains($0.id) && !skipped.contains($0.id) } }

    public mutating func skip(_ ids: Set<Int>) {
        skipped.formUnion(ids.subtracting(captured))
    }

    /// The pending points on one side (all heights) within ±`halfWidth` degrees of heading.
    public func side(around azimuth: Double, halfWidth: Double = 60) -> Set<Int> {
        Set(pending.filter { abs(CaptureDome.signedAzimuthDelta(from: azimuth, to: $0.azimuthDegrees)) <= halfWidth }.map(\.id))
    }

    /// The photo of `target` was saved successfully.
    public mutating func markCaptured(_ target: Int, distance: Double) {
        captured.insert(target)
        skipped.remove(target)
        if referenceDistance == nil { referenceDistance = distance }
    }

    /// Points already done that must be retaken (the photo came out blurry): they are pending again.
    public mutating func reopen(_ ids: some Sequence<Int>) {
        captured.subtract(ids)
        steadySince = nil
    }

    /// A shot was no good (blurry): the point stays pending and stillness is required again.
    public mutating func shotRejected() { steadySince = nil }

    public mutating func update(_ frame: Frame) -> Decision {
        let view = CaptureDome.direction(camera: frame.cameraPosition, center: center)
        let toCenter = simd_normalize(center - frame.cameraPosition)
        let aimError = acos(max(-1, min(1, simd_dot(simd_normalize(frame.cameraForward), toCenter)))) * 180 / .pi
        let next = dome.next(from: view, excluding: captured.union(skipped))

        // Image speed (rotation + displacement seen from the part): median against the recent frames.
        history.removeAll { frame.time - $0.time > configuration.motionWindow + 1e-6 || $0.time > frame.time }
        let speeds = history.filter { frame.time - $0.time >= configuration.motionBaseline - 1e-6 }.map { ref -> Double in
            let c = max(-1, min(1, simd_dot(simd_normalize(frame.cameraForward), simd_normalize(ref.cameraForward))))
            let turn = acos(c) * 180 / .pi
            let slide = simd_length(frame.cameraPosition - ref.cameraPosition) / max(view.distance, 0.05) * 180 / .pi
            return (turn + slide) / (frame.time - ref.time)
        }.sorted()
        imageMotion = speeds.isEmpty ? 0 : speeds[speeds.count / 2]
        history.append(frame)

        func decision(_ hint: Hint, fire: DomeTarget? = nil) -> Decision {
            Decision(fire: fire, hint: hint, next: next, view: view, aimErrorDegrees: aimError)
        }
        func moveHint() -> Hint {
            guard let next else { return .complete }
            return .move(horizontal: CaptureDome.signedAzimuthDelta(from: view.azimuthDegrees, to: next.azimuthDegrees),
                         vertical: next.elevationDegrees - view.elevationDegrees)
        }

        if isComplete { steadySince = nil; return decision(.complete) }
        guard frame.trackingNormal else { steadySince = nil; return decision(.trackingLimited) }
        guard aimError <= configuration.maxAimErrorDegrees else { steadySince = nil; return decision(.aimAtObject) }
        if let minimum = configuration.minimumDistance, view.distance < minimum {
            steadySince = nil
            return decision(.tooCloseToFocus)
        }
        if let ref = referenceDistance ?? configuration.preferredDistance {
            // No photo yet, so stricter: that first distance is the one that will be asked for in all of them.
            let range = referenceDistance == nil ? 0.75...1.4 : configuration.distanceRange
            let ratio = view.distance / ref
            if ratio < range.lowerBound { steadySince = nil; return decision(.moveFarther) }
            if ratio > range.upperBound { steadySince = nil; return decision(.moveCloser) }
        }
        guard let near = dome.nearest(to: view, excluding: captured), near.degrees <= configuration.captureRadiusDegrees else {
            steadySince = nil
            return decision(moveHint())
        }
        guard imageMotion <= configuration.maxImageMotion else {
            steadySince = nil
            return decision(.slowDown)
        }
        let since = steadySince ?? frame.time
        steadySince = since
        let held = frame.time - since
        guard held >= configuration.steadySeconds, !frame.busy, frame.time - lastFire >= configuration.minimumInterval else {
            return decision(.holdSteady(min(1, held / configuration.steadySeconds)))
        }
        lastFire = frame.time
        steadySince = nil
        return decision(.holdSteady(1), fire: near.target)
    }
}

// MARK: - How far away to photograph

/// Distance and size of the part: it should fill a good part of the photo without getting closer than the iPhone can focus.
public enum CaptureFraming {
    public enum Size: String, Sendable, Equatable {
        case small, medium, large

        public var displayName: String {
            switch self {
            case .small: "small"
            case .medium: "medium"
            case .large: "large"
            }
        }
    }

    /// Radius of the sphere enclosing the part (m).
    public static func enclosingRadius(radius: Double, height: Double) -> Double { (radius * radius + height * height / 4).squareRoot() }

    public static func size(radius: Double, height: Double) -> Size {
        let r = enclosingRadius(radius: radius, height: height)
        return r < 0.04 ? .small : r > 0.2 ? .large : .medium
    }

    /// Distance at which the part (its bounding sphere) takes up `fill` of the short side of the photo, without going below
    /// `minimumFocus` × 1.1. `fieldOfView`: field of view of the short side (rad).
    public static func preferredDistance(radius: Double, height: Double, fieldOfView: Double, fill: Double = 0.6,
                                         minimumFocus: Double? = nil) -> Double {
        let r = enclosingRadius(radius: radius, height: height)
        let d = r / tan(max(0.05, fill * fieldOfView / 2))
        return max(d, (minimumFocus ?? 0) * 1.1, 0.1)
    }

    /// Fraction of the short side the part takes up at `distance`.
    public static func fill(radius: Double, height: Double, distance: Double, fieldOfView: Double) -> Double {
        let r = enclosingRadius(radius: radius, height: height)
        return 2 * atan(r / max(distance, 1e-3)) / fieldOfView
    }
}

// MARK: - Where the part is

/// Center and size of the part from what ARKit sees.
public enum ObjectLocator {
    public struct Estimate: Sendable, Equatable {
        public var center: SIMD3<Double>
        /// Horizontal radius (m).
        public var radius: Double
        /// Height above the table (m).
        public var height: Double
        public var tableHeight: Double?

        public init(center: SIMD3<Double>, radius: Double, height: Double, tableHeight: Double?) {
            self.center = center
            self.radius = radius
            self.height = height
            self.tableHeight = tableHeight
        }
    }

    /// From 3D points of the part (ARKit feature points that fall inside the Vision mask). Robust to stray points: medians
    /// and percentiles, not extremes.
    public static func estimate(points: [SIMD3<Double>], tableHeight: Double?) -> Estimate? {
        guard points.count >= 6 else { return nil }
        let cx = percentile(points.map(\.x).sorted(), 0.5), cz = percentile(points.map(\.z).sorted(), 0.5)
        func radial(_ p: SIMD3<Double>) -> Double { ((p.x - cx) * (p.x - cx) + (p.z - cz) * (p.z - cz)).squareRoot() }
        // Discard points far from the central cluster in plan view (background that slipped into the mask): they would bias
        // the height.
        let typical = percentile(points.map(radial).sorted(), 0.5)
        let kept = points.filter { radial($0) <= max(3 * typical, 0.02) }
        guard kept.count >= 6 else { return nil }
        let ys = kept.map(\.y).sorted()
        let bottom = tableHeight ?? percentile(ys, 0.05)
        let top = max(percentile(ys, 0.95), bottom + 0.01)
        let radius = max(0.01, percentile(kept.map(radial).sorted(), 0.85))
        return Estimate(center: SIMD3(cx, (bottom + top) / 2, cz), radius: radius, height: top - bottom, tableHeight: tableHeight)
    }

    /// Without enough points: the ray through the mask center against the table plane gives the base, and the size of the
    /// mask in the image (fraction of the field of view) gives the size.
    public static func estimate(rayOrigin: SIMD3<Double>, rayDirection: SIMD3<Double>, tableHeight: Double,
                                maskWidthRadians: Double, maskHeightRadians: Double) -> Estimate? {
        guard let hit = intersect(origin: rayOrigin, direction: rayDirection, planeHeight: tableHeight) else { return nil }
        let distance = simd_length(hit - rayOrigin)
        let width = 2 * distance * tan(maskWidthRadians / 2)
        let height = max(0.01, 2 * distance * tan(maskHeightRadians / 2))
        // The ray through the silhouette center hits the table behind the base: it is brought forward half a width toward
        // the camera.
        var horizontal = rayOrigin - hit
        horizontal.y = 0
        let base = simd_length(horizontal) > 1e-6 ? hit + simd_normalize(horizontal) * (width / 2) : hit
        return Estimate(center: SIMD3(base.x, tableHeight + height / 2, base.z), radius: max(0.01, width / 2), height: height,
                        tableHeight: tableHeight)
    }

    /// From the silhouette and the height of the table. The lowest point of the silhouette is where the part touches the table in
    /// front; its width gives the radius, and the ray through its top, the height at the far edge.
    ///
    /// A single silhouette does not tell a tall part from a long one lying down: it is taken as deep as it is wide, unless
    /// `near`, where the part is expected (the middle of the sheet), fits the other one better.
    /// - Parameters: directions from the camera toward the middle of the lower and upper edges of the silhouette and toward the
    ///   middle of its sides.
    public static func estimate(rayOrigin o: SIMD3<Double>, bottom: SIMD3<Double>, top: SIMD3<Double>, left: SIMD3<Double>, right: SIMD3<Double>,
                                tableHeight: Double, near expected: SIMD3<Double>? = nil) -> Estimate? {
        guard let front = intersect(origin: o, direction: bottom, planeHeight: tableHeight) else { return nil }
        let above = o.y - tableHeight, flat = SIMD3(front.x - o.x, 0, front.z - o.z), near = simd_length(flat)
        let ahead = near > 1e-6 ? flat / near : simd_normalize(SIMD3(top.x, 0, top.z))
        let opening = tan(acos(min(1, simd_dot(simd_normalize(left), simd_normalize(right)))) / 2)
        var radius = simd_length(front - o) * opening
        radius = max(0.005, ((near + radius) * (near + radius) + above * above).squareRoot() * opening)
        let slope = top.y / max(1e-6, simd_dot(SIMD3(top.x, 0, top.z), ahead))
        func made(half: Double, height: Double) -> Estimate {
            let height = min(max(0.01, height), 1), middle = SIMD3(o.x, 0, o.z) + ahead * (near + half)
            return Estimate(center: SIMD3(middle.x, tableHeight + height / 2, middle.z), radius: max(radius, half), height: height, tableHeight: tableHeight)
        }
        let height = above + slope * (near + 2 * radius)
        guard slope < 0 else { return made(half: radius, height: height) }
        var lying = made(half: max(0.005, min(3 * radius, ((above - 0.01) / -slope - near) / 2)), height: 0.01)
        // Lying down, the middle of the silhouette is the middle of the part, also if it is seen at an angle.
        if let middle = intersect(origin: o, direction: simd_normalize(left) + simd_normalize(right), planeHeight: tableHeight + 0.005) { lying.center = middle }
        guard height >= 0.01 else { return lying }
        let standing = made(half: radius, height: height)
        guard let expected else { return standing }
        func away(_ e: Estimate) -> Double { simd_length(SIMD2(e.center.x - expected.x, e.center.z - expected.z)) }
        // In doubt, standing: too much height does no harm, and too little would make the Mac cut the part.
        return away(lying) + 0.02 < away(standing) ? lying : standing
    }

    /// Intersection of a ray with the horizontal plane `y = planeHeight` (forward only).
    public static func intersect(origin: SIMD3<Double>, direction: SIMD3<Double>, planeHeight: Double) -> SIMD3<Double>? {
        guard abs(direction.y) > 1e-6 else { return nil }
        let t = (planeHeight - origin.y) / direction.y
        return t > 0 ? origin + direction * t : nil
    }

    /// Closest point (least squares) to a bundle of rays: where the optical axes of the photos cross, which is the center
    /// of the part if it has been aimed at. `nil` if the rays are almost parallel.
    public static func closestPoint(toRays rays: [(origin: SIMD3<Double>, direction: SIMD3<Double>)]) -> SIMD3<Double>? {
        guard rays.count >= 2 else { return nil }
        var a = simd_double3x3(0), b = SIMD3<Double>(repeating: 0)
        for ray in rays {
            let d = simd_normalize(ray.direction)
            let m = matrix_identity_double3x3 - simd_double3x3(columns: (d * d.x, d * d.y, d * d.z))
            a += m
            b += m * ray.origin
        }
        guard abs(a.determinant) > 1e-9 else { return nil }
        return a.inverse * b
    }

    /// Center refined with the optical axes of the photos already taken, if they are well spread (≥ 45° of heading) and the
    /// result does not stray far from the initial estimate (the part does not move), unless they all cross almost at one point:
    /// then it was the estimate that was wrong. It is never under the table.
    public static func refinedCenter(initial: SIMD3<Double>, rays: [(origin: SIMD3<Double>, direction: SIMD3<Double>)],
                                     tableHeight: Double? = nil) -> SIMD3<Double>? {
        guard rays.count >= 6 else { return nil }
        let azimuths = rays.map { CaptureDome.direction(camera: $0.origin, center: initial).azimuthDegrees }
        var spread = 0.0
        for a in azimuths { for b in azimuths { spread = max(spread, abs(CaptureDome.signedAzimuthDelta(from: a, to: b))) } }
        guard spread >= 45, var p = closestPoint(toRays: rays) else { return nil }
        let typical = rays.map { simd_length($0.origin - initial) }.sorted()[rays.count / 2]
        let miss = rays.map { r in simd_length(simd_cross(simd_normalize(r.direction), p - r.origin)) }.sorted()[rays.count * 3 / 4]
        let reach = rays.map { simd_length($0.origin - p) }.sorted()[rays.count / 2]
        guard simd_length(p - initial) <= 0.35 * typical || miss < 0.06 * reach else { return nil }
        if let tableHeight { p.y = max(p.y, tableHeight + 0.01) }
        return p
    }

    static func percentile(_ sorted: [Double], _ q: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let i = min(sorted.count - 1, max(0, Int((Double(sorted.count - 1) * q).rounded())))
        return sorted[i]
    }
}
