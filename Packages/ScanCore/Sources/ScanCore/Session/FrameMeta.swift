import Foundation

/// Quality metrics computed on the GPU (MPS) on a downscaled version of the photo.
public struct FrameQuality: Codable, Sendable, Equatable {
    /// Variance of the Laplacian response (RGB average). Higher = sharper.
    public var laplacianVariance: Double
    /// Mean normalized luminance [0, 1].
    public var lumaMean: Double
    /// Luminance variance (global contrast).
    public var lumaVariance: Double
    /// Fraction of pixels with any channel ≥ 0.98 (burned out).
    public var clippedHighFraction: Double
    /// Fraction of pixels with all channels ≤ 0.02 (black).
    public var clippedLowFraction: Double
    /// Size of the analysis buffer; scores are only comparable at the same size.
    public var analysisSize: PixelSize

    public init(
        laplacianVariance: Double,
        lumaMean: Double,
        lumaVariance: Double,
        clippedHighFraction: Double,
        clippedLowFraction: Double,
        analysisSize: PixelSize
    ) {
        self.laplacianVariance = laplacianVariance
        self.lumaMean = lumaMean
        self.lumaVariance = lumaVariance
        self.clippedHighFraction = clippedHighFraction
        self.clippedLowFraction = clippedLowFraction
        self.analysisSize = analysisSize
    }

    /// Readable sharpness score (×10⁴ of the Laplacian variance).
    public var sharpnessScore: Double { laplacianVariance * 10_000 }
}

/// `meta/NNNN.json`
public struct FrameMeta: Codable, Sendable, Equatable {
    public var index: Int
    public var quality: FrameQuality?
    /// Estimated elevation of the shot from gravity (degrees above the horizon; negative = looking down).
    public var estimatedPitchDegrees: Double?
    /// Version of the scoring algorithm, to invalidate caches.
    public var scorerVersion: Int
    /// SHA-256 of the photo it was computed on (to invalidate if it changes).
    public var frameSHA256: String?
    /// Requested analysis long side: scores are only compared between photos analyzed at the same size.
    public var analysisLongSide: Int?

    public init(index: Int, quality: FrameQuality?, estimatedPitchDegrees: Double? = nil, scorerVersion: Int, frameSHA256: String? = nil,
                analysisLongSide: Int? = nil) {
        self.index = index
        self.quality = quality
        self.estimatedPitchDegrees = estimatedPitchDegrees
        self.scorerVersion = scorerVersion
        self.frameSHA256 = frameSHA256
        self.analysisLongSide = analysisLongSide
    }
}
