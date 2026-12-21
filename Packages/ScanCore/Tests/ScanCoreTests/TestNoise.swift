import Foundation

/// Noise for the tests: always the same, so a failure means that the code changed. With SCANIT_TEST_SEED=n another noise
/// is tried: that is how to see how much margin a test has.
struct TestNoise: RandomNumberGenerator {
    private static let base = ProcessInfo.processInfo.environment["SCANIT_TEST_SEED"].flatMap(UInt64.init) ?? 1
    private var state: UInt64

    /// `salt` tells apart several uses within the same test.
    init(_ salt: Int = 0) { state = (Self.base &* 0x2545_F491_4F6C_DD1D) ^ (UInt64(truncatingIfNeeded: salt) &* 0x9E37_79B9_7F4A_7C15) }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
