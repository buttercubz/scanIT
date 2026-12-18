import Foundation

/// Métricas de calidad calculadas en GPU (MPS) sobre una versión reducida de la foto.
public struct FrameQuality: Codable, Sendable, Equatable {
    /// Varianza de la respuesta laplaciana (promedio RGB). Mayor = más nítida.
    public var laplacianVariance: Double
    /// Media de luminancia normalizada [0, 1].
    public var lumaMean: Double
    /// Varianza de luminancia (contraste global).
    public var lumaVariance: Double
    /// Fracción de píxeles con algún canal ≥ 0.98 (quemados).
    public var clippedHighFraction: Double
    /// Fracción de píxeles con todos los canales ≤ 0.02 (negros).
    public var clippedLowFraction: Double
    /// Tamaño del búfer de análisis; las puntuaciones solo son comparables a igual tamaño.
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

    /// Puntuación de nitidez legible (×10⁴ de la varianza laplaciana).
    public var sharpnessScore: Double { laplacianVariance * 10_000 }
}

/// `meta/NNNN.json`
public struct FrameMeta: Codable, Sendable, Equatable {
    public var index: Int
    public var quality: FrameQuality?
    /// Elevación estimada de la toma a partir de la gravedad (grados sobre el horizonte; negativo = picado).
    public var estimatedPitchDegrees: Double?
    /// Versión del algoritmo de puntuación, para invalidar cachés.
    public var scorerVersion: Int
    /// SHA-256 de la foto sobre la que se calculó (para invalidar si cambia).
    public var frameSHA256: String?
    /// Lado largo de análisis pedido: las puntuaciones solo se comparan entre fotos analizadas al mismo tamaño.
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
