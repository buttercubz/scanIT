import Foundation

/// Pose de ARKit de una toma de la captura guiada.
///
/// Marco del mundo de ARKit de su pasada: metros, eje Y hacia arriba (alineado con la gravedad), origen y rumbo
/// arbitrarios por pasada. Cada pasada (normal, volteada) tiene su propio mundo: solo se comparan poses de la
/// misma pasada.
public struct ARKitShotPose: Codable, Sendable, Equatable {
    /// 1 = primera pasada (pieza en su posición), 2 = pieza volteada, …
    public var pass: Int
    /// Centro óptico de la cámara en el mundo de la pasada (m).
    public var position: Vector3
    /// Eje óptico (unitario, hacia donde mira la cámara).
    public var forward: Vector3
    /// `ARCamera.transform` completo (cámara → mundo, 16 valores por columnas). Ejes de ARKit en la orientación
    /// nativa del sensor (horizontal): +X derecha, +Y arriba, −Z hacia delante.
    public var transform: [Double]
    /// `normal` o el motivo por el que el seguimiento era limitado en el disparo.
    public var tracking: String

    public init(pass: Int, position: Vector3, forward: Vector3, transform: [Double], tracking: String = "normal") {
        self.pass = pass
        self.position = position
        self.forward = forward
        self.transform = transform
        self.tracking = tracking
    }
}

/// Lo que el iPhone sabe de la pieza durante la captura guiada (una entrada por pasada).
public struct GuidedCaptureInfo: Codable, Sendable, Equatable {
    public struct Pass: Codable, Sendable, Equatable {
        public var id: Int
        public var flipped: Bool
        /// Centro de la pieza en el mundo ARKit de la pasada (m). Se afina con la intersección de los ejes ópticos.
        public var center: Vector3
        /// Radio horizontal aproximado de la pieza (m), medido con la máscara de Vision y los puntos de ARKit.
        public var radius: Double
        /// Altura aproximada de la pieza sobre la mesa (m).
        public var height: Double
        /// Altura (Y) del plano de la mesa en el mundo de la pasada, si ARKit lo detectó (m).
        public var tableHeight: Double?
        /// Puntos de la cúpula de esta pasada y los ya fotografiados (ids de `CaptureDome`).
        public var targetsTotal: Int
        public var capturedTargets: [Int]
        /// La pieza se giró a mano sobre la mesa (grados, alrededor de la vertical) antes de esta pasada, para
        /// fotografiar desde el mismo sitio el lado al que no se llegaba. `nil` = no se movió.
        public var rotationDegrees: Double?
        /// Puntos que se saltaron (no se llegaba).
        public var skippedTargets: [Int]?
        /// Captura girando la pieza en el sitio: alcance elegido (`CaptureDome.Reach`), número de giro (0 = sin girar),
        /// rumbo desde el que se fotografía (mundo ARKit) y qué puntos de la cúpula entera tocaban en esta pasada.
        public var reach: String?
        public var turn: Int?
        public var userAzimuth: Double?
        public var targetIDs: [Int]?
        /// El giro se midió con la hoja de calibración (que giró con la pieza) y no es el nominal.
        public var rotationMeasured: Bool?
        /// La hoja giró con la pieza: sigue fija respecto a ella y vale para la escala. Si la pieza giró sobre la hoja
        /// quieta, en el modelo la hoja sale en dos sitios y esas fotos no cuentan para la escala de la hoja.
        public var sheetTurned: Bool?

        /// La pieza se movió respecto al entorno (volteada o girada): el Mac necesita aislarla en cada foto para unir
        /// las pasadas.
        public var movedPart: Bool { flipped || rotationDegrees != nil }

        public init(id: Int, flipped: Bool, center: Vector3, radius: Double, height: Double, tableHeight: Double?,
                    targetsTotal: Int, capturedTargets: [Int] = [], rotationDegrees: Double? = nil) {
            self.rotationDegrees = rotationDegrees
            self.id = id
            self.flipped = flipped
            self.center = center
            self.radius = radius
            self.height = height
            self.tableHeight = tableHeight
            self.targetsTotal = targetsTotal
            self.capturedTargets = capturedTargets
        }
    }

    public var passes: [Pass]
    /// Tamaño de las fotos de ARKit (vertical) y si llegaron a la resolución completa del sensor.
    public var photoSize: PixelSize?

    public init(passes: [Pass] = [], photoSize: PixelSize? = nil) {
        self.passes = passes
        self.photoSize = photoSize
    }
}

/// Escala métrica comparando las posiciones de la cámara medidas por ARKit (metros reales, por la IMU)
/// con las que reconstruye la fotogrametría (unidades del modelo). Funciona en cualquier iPhone.
public struct ARKitScaleEstimate: Codable, Sendable, Equatable {
    /// Mismo significado que `ScaleCalibration.factor`.
    public var factor: Double
    /// Desviación absoluta mediana de los cocientes de distancias, relativa (0.01 = 1 %).
    public var relativeMAD: Double
    /// Parejas de cámaras usadas y tomas con pose en ambos lados.
    public var pairsUsed: Int
    public var shotsUsed: Int
    /// Error residual tras alinear las trayectorias (similitud), en milímetros reales.
    public var residualRMSMillimeters: Double
    public var estimatedAt: Date

    public init(factor: Double, relativeMAD: Double, pairsUsed: Int, shotsUsed: Int, residualRMSMillimeters: Double,
                estimatedAt: Date = Date()) {
        self.factor = factor
        self.relativeMAD = relativeMAD
        self.pairsUsed = pairsUsed
        self.shotsUsed = shotsUsed
        self.residualRMSMillimeters = residualRMSMillimeters
        self.estimatedAt = estimatedAt
    }
}
