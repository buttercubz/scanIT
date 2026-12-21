import Foundation
import simd

// Single-capture logic: check before starting, dome, voice-guided TrueDepth pass and review before picking up the part. No
// camera or ARKit: tested entirely with tests.

/// Pass with the front camera (TrueDepth) within a guided scan. The screen faces the part and cannot be seen, so the
/// guidance is by voice: how much is left at each height, and whether to move closer or farther based on each photo's
/// depth.
public struct FrontPassGuide: Sendable, Equatable {
    /// Good distance (m). Measured against the sheet: 1.1 mm of noise at 15–20 cm, 2.2 at 25–30 and 3.5 at 30–35.
    public static let goodDistance = 0.14...0.26

    /// Minimum separation between views: less than in free manual mode (20°), because here 12 per turn are requested and at
    /// mid height with 20° the spacing would have to be exact.
    public static let separationDegrees = 15.0

    /// Photos requested at each height (depending on how far the part can be circled).
    public private(set) var goals: [DomeBand: Int]
    public private(set) var counts: [DomeBand: Int] = [:]
    public private(set) var lastDistance: Double?

    /// Below this height (m) a part cannot be looked at almost horizontally: the front camera is at the very top of the
    /// phone, about 15 cm from its edge, and resting on the table it looks over the part.
    public static let lowestObject = 0.09
    /// Farther than this (m) it is not the part: it is the room, or your face when you turn the phone to look at the
    /// screen.
    public static let farthest = 0.5
    /// Tilt (degrees) beyond which the camera looks up: the part is not there either.
    public static let highestLook = 12.0

    public init(reach: CaptureDome.Reach = .full, objectHeight: Double? = nil) {
        goals = switch reach {
        case .full: [.low: 12, .mid: 12, .high: 6]
        case .half: [.low: 7, .mid: 7, .high: 4]
        case .front: [.low: 5, .mid: 5, .high: 3]
        }
        if let objectHeight, objectHeight < Self.lowestObject { moveLowToMid() }
    }

    /// The missing low photos are requested at mid height (half of them: there the views overlap more).
    private mutating func moveLowToMid() {
        let missing = goals[.low, default: 0] - done(.low)
        goals[.low] = done(.low)
        goals[.mid, default: 0] += (missing + 1) / 2
    }

    /// A while without getting any low photo: it cannot be reached. Move on to the next height instead of asking forever.
    /// The other heights can always be reached.
    @discardableResult
    public mutating func giveUpLow() -> Bool {
        guard currentBand == .low else { return false }
        moveLowToMid()
        return true
    }

    /// Height of a photo from the camera tilt (negative = looking down).
    public static func band(elevationDegrees e: Double) -> DomeBand {
        e > RingFollower.lowMidBoundary ? .low : e > RingFollower.midHighBoundary ? .mid : .high
    }

    public mutating func record(elevationDegrees: Double, distance: Double?) {
        counts[Self.band(elevationDegrees: elevationDegrees), default: 0] += 1
        lastDistance = distance
    }

    public func done(_ band: DomeBand) -> Int { min(counts[band, default: 0], goals[band, default: 0]) }
    public var total: Int { goals.values.reduce(0, +) }
    /// What has been done that counts (extra photos at one height do not replace those missing at another).
    public var completed: Int { DomeBand.allCases.map(done).reduce(0, +) }
    public var isComplete: Bool { completed >= total }
    /// Height up next: from bottom to top.
    public var currentBand: DomeBand? { DomeBand.allCases.first { done($0) < goals[$0, default: 0] } }

    public enum Advice: Sendable, Equatable {
        case closer, farther
        case higher(DomeBand), lower(DomeBand)
        case keepGoing(DomeBand, remaining: Int)
        case complete
    }

    /// What to say now with the phone at this tilt.
    public func advice(elevationDegrees: Double) -> Advice {
        guard let target = currentBand else { return .complete }
        if let d = lastDistance {
            if d > Self.goodDistance.upperBound { return .closer }
            if d < Self.goodDistance.lowerBound { return .farther }
        }
        let now = Self.band(elevationDegrees: elevationDegrees)
        if now < target { return .higher(target) }
        if now > target { return .lower(target) }
        return .keepGoing(target, remaining: goals[target, default: 0] - done(target))
    }
}

extension FrontPassGuide.Advice {
    /// Short phrase for the voice (and for the screen).
    public var spoken: String {
        switch self {
        case .closer: "Move a bit closer"
        case .farther: "Move a bit farther"
        case .higher(.high): "Move up more: look at the part from above"
        case .higher: "Move up a bit and look down"
        case .lower: "Move down a bit"
        case .keepGoing(_, let n): n == 1 ? "Keep going around: one left at this height" : "Keep going around: \(n) left at this height"
        case .complete: "Done, you can turn the phone now"
        }
    }
}

extension DepthEncoding {
    /// Distance to the part (m) in a front-camera depth map: the closest thing in the center of the image (25th percentile
    /// of the valid pixels in the central 40%). `nil` if there is hardly any data.
    public func partDistance(values: [Float], width: Int, height: Int) -> Double? {
        guard width > 4, height > 4, values.count >= width * height else { return nil }
        var center: [Float] = []
        for y in stride(from: height * 3 / 10, to: height * 7 / 10, by: 2) {
            for x in stride(from: width * 3 / 10, to: width * 7 / 10, by: 2) { center.append(values[y * width + x]) }
        }
        let valid = meters(center).filter { $0.isFinite && $0 > 0.05 && $0 < 3 }.sorted()
        guard valid.count * 5 >= center.count else { return nil }
        return Double(valid[valid.count / 4])
    }
}

/// Is the sheet printed at its size? ARKit measures in meters where the codes fall: if they come out closer together than
/// the sheet measurements say, the printer shrank it (an A4 "fitted" to Letter comes out at 94% and the whole scan, 6%
/// large).
public struct SheetSizeCheck: Sendable, Equatable {
    /// ARKit is off by 1–3% at short distances: below that nothing is said.
    public static let tolerance = 0.04
    public static let minimumReadings = 5

    public enum Verdict: Sendable, Equatable {
        case measuring
        case matches
        /// Real size relative to the sheet measurements (0.94 = shrunk by 6%).
        case wrongSize(Double)
    }

    public private(set) var readings: [Double] = []

    public init() {}

    /// One reading: where the codes are in the world (m). `nominal`: centers in mm with the measurements the user gave.
    public mutating func add(world: [Int: SIMD3<Double>], nominal: [Int: SIMD2<Double>]) {
        let ids = world.keys.filter { nominal[$0] != nil }.sorted()
        var ratios: [Double] = []
        for (i, a) in ids.enumerated() {
            for b in ids[(i + 1)...] {
                let expected = simd_distance(nominal[a]!, nominal[b]!) / 1000
                // Codes close together give noisy measurements: only separated pairs.
                guard expected > 0.1 else { continue }
                ratios.append(simd_distance(world[a]!, world[b]!) / expected)
            }
        }
        guard !ratios.isEmpty else { return }
        ratios.sort()
        // Nobody prints it that badly: the rays have hit another surface, not the table.
        guard (0.7...1.4).contains(ratios[ratios.count / 2]) else { return }
        readings.append(ratios[ratios.count / 2])
        if readings.count > 25 { readings.removeFirst() }
    }

    public var scale: Double? {
        guard readings.count >= Self.minimumReadings else { return nil }
        return readings.sorted()[readings.count / 2]
    }

    public var verdict: Verdict {
        guard let scale else { return .measuring }
        return abs(scale - 1) > Self.tolerance ? .wrongSize(scale) : .matches
    }
}

/// How the part looks before starting: how many texture points ARKit finds on it and under what light.
public struct PartAppearance: Sendable, Equatable {
    /// ARKit points inside the silhouette in one frame.
    public var features: Int
    /// Median brightness of the part (0…1).
    public var brightness: Double

    public init(features: Int, brightness: Double) {
        self.features = features
        self.brightness = brightness
    }

    public var isDark: Bool { brightness < 0.18 }
    public var isPlain: Bool { features < 12 }

    /// The TrueDepth pass helps when the photos are not enough: dark or smooth part (real blower: 194 texture points
    /// against 3017 for the can), or without the sheet (it gives the scale). With a complete dome of a patterned part it
    /// barely changes anything.
    public static func frontPassReason(_ part: PartAppearance?, hasSheet: Bool) -> String? {
        if let part, part.isDark, part.isPlain { return "The part is dark and smooth: photos alone may fall short" }
        if let part, part.isPlain { return "The part is smooth: the photos find few points on it" }
        if let part, part.isDark { return "The part is dark: infrared depth helps" }
        if !hasSheet { return "Without the sheet, it gives a second scale measurement" }
        return nil
    }

    /// What to say about the face the part rests on, when no photo shows it. The photos of a flipped part are placed by
    /// matching the part itself: on a smooth or dark one there is nothing to match, and a whole pass would be wasted.
    public static func undersideAdvice(_ part: PartAppearance?) -> String {
        guard let part, part.isPlain || part.isDark else {
            return "The bottom isn't in any photo: the Mac will leave it flat. If it isn't, flip the part and do one more pass."
        }
        return "The bottom isn't in any photo: the Mac will leave it flat. If it isn't, flip the part and take 3 or 4: on one this \(part.isPlain ? "smooth" : "dark") they rarely give shape, but the AI sees what it's like."
    }

    public var advice: String? {
        isPlain ? "\(isDark ? "Dark, smooth" : "Smooth") part: a few bits of patterned tape, or matte spray, improve the model a lot"
            : isDark ? "Dark part: give it more light" : nil
    }
}

/// The exposure of a photo against the one that was locked. In a real TrueDepth scan the lock was lost and 100 photos came
/// out at 1/24 s with the ISO changing, without warning.
public enum ExposureLock {
    public static func holds(lockedSeconds: Double, photoSeconds: Double) -> Bool {
        guard lockedSeconds > 0, photoSeconds > 0 else { return true }
        return abs(log2(photoSeconds / lockedSeconds)) < 0.4 // a third of a stop
    }
}

/// What is worth redoing before moving or picking up the part.
public struct CaptureReview: Sendable, Equatable {
    public enum Issue: Sendable, Equatable {
        case blurry(targets: [Int])
        case skipped(Int)
        /// The sheet (with the part on top) moved during the pass, in mm.
        case moved(Double)
        case exposureLost(Int)
        case frontIncomplete(done: Int, total: Int)
    }

    public var issues: [Issue]

    /// - Parameter shift: how much the sheet moved between the start and the end (m and degrees).
    public init(blurry: [Int] = [], skipped: Int = 0, shift: (meters: Double, degrees: Double)? = nil, exposureLost: Int = 0,
                front: FrontPassGuide? = nil) {
        var out: [Issue] = []
        // Placing the sheet with ARKit jitters by a few millimeters: only a clear movement counts.
        if let shift, shift.meters > 0.015 || shift.degrees > 5 { out.append(.moved(max(shift.meters * 1000, 0))) }
        if !blurry.isEmpty { out.append(.blurry(targets: blurry.sorted())) }
        if skipped > 0 { out.append(.skipped(skipped)) }
        if exposureLost > 0 { out.append(.exposureLost(exposureLost)) }
        if let front, !front.isComplete { out.append(.frontIncomplete(done: front.completed, total: front.total)) }
        issues = out
    }

    public var isClean: Bool { issues.isEmpty }
    public var repeatable: [Int] { issues.flatMap { if case .blurry(let t) = $0 { t } else { [Int]() } } }
}

extension CaptureReview.Issue {
    public var text: String {
        switch self {
        case .blurry(let t): t.count == 1 ? "1 photo came out blurry" : "\(t.count) photos came out blurry"
        case .skipped(let n): "\(n) \(n == 1 ? "point skipped" : "points skipped")"
        case .moved(let mm): String(format: "The sheet moved about %.0f mm during the scan: it is worth redoing it", mm)
        case .exposureLost(let n): "\(n) \(n == 1 ? "photo came out" : "photos came out") with a different exposure"
        case .frontIncomplete(let done, let total): "TrueDepth: \(done) of \(total) photos"
        }
    }
}
