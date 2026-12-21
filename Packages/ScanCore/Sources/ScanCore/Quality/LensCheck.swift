import CoreGraphics
import Foundation
import simd
import Vision

/// Fingerprint or grease on the lens: Apple's detector (`DetectLensSmudgeRequest`, included in the system).
///
/// A haze takes contrast away from all the photos of the scan and is not seen on screen. In 29 clean real photos it gave
/// 0.00–0.03, and with a simulated haze of 20% or more, almost always 1.00. It also gives 1.00 with an image that is blurry
/// from motion or very out of focus, so a single reading says nothing: see `LensCheck`.
public enum LensSmudge {
    /// Long side of the image: at 720 px it missed almost half of the hazes.
    public static let imageLongSide = 1600

    /// 0 (clean) … 1 (dirty); `nil` if Vision is not available (simulator).
    public static func confidence(in image: CGImage) async -> Float? {
        try? await DetectLensSmudgeRequest().perform(on: image, orientation: nil).confidence
    }
}

/// Decides whether to warn. Dirt is in every image; motion and defocus, only in some: several high readings in a row are
/// needed, and a single low one proves the lens is clean.
public struct LensCheck: Sendable, Equatable {
    public enum Change: Sendable, Equatable { case dirty, clean }

    public static let dirtyAbove: Float = 0.9
    public static let cleanBelow: Float = 0.5
    /// High readings in a row to warn.
    public static let needed = 4

    public private(set) var isDirty = false
    /// Clean readings since the start (or since the last warning).
    public private(set) var cleanReads = 0
    private var streak = 0

    public init() {}

    @discardableResult
    public mutating func add(_ confidence: Float) -> Change? {
        if confidence >= Self.dirtyAbove {
            streak += 1
            guard streak >= Self.needed, !isDirty else { return nil }
            isDirty = true
            cleanReads = 0
            return .dirty
        }
        guard confidence < Self.cleanBelow else { return nil }
        streak = 0
        cleanReads += 1
        guard isDirty else { return nil }
        isDirty = false
        return .clean
    }

    /// Once proven clean, looking now and then is enough (someone may touch the lens halfway through the scan).
    public func isDue(_ count: Int) -> Bool { isDirty || streak > 0 || cleanReads < 3 || count % 6 == 0 }

    /// Between two poses `seconds` apart, the phone was still enough for the image not to come out blurry (6°/s and 4 cm/s:
    /// about 2–3 pixels at 1/60 s).
    public static func isSteady(_ a: simd_float4x4, _ b: simd_float4x4, seconds: Double) -> Bool {
        guard seconds > 0 else { return false }
        let move = Double(simd_distance(a.columns.3, b.columns.3))
        let c = Double(simd_dot(simd_normalize(simd_make_float3(a.columns.2)), simd_normalize(simd_make_float3(b.columns.2))))
        return move / seconds < 0.04 && acos(min(1, max(-1, c))) * 180 / .pi / seconds < 6
    }
}
