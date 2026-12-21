import Foundation
import simd

// Lógica de la captura única: comprobar antes de empezar, cúpula, pasada TrueDepth guiada por voz y revisión antes de
// recoger la pieza. Sin cámara ni ARKit: se prueba entera con tests.

/// Pasada con la cámara frontal (TrueDepth) dentro de un escaneo guiado. La pantalla mira a la pieza y no se ve, así que
/// la guía va por voz: cuánto falta a cada altura, y si hay que acercarse o alejarse según la profundidad de cada foto.
public struct FrontPassGuide: Sendable, Equatable {
    /// Distancia buena (m). Medido contra la hoja: 1,1 mm de ruido a 15–20 cm, 2,2 a 25–30 y 3,5 a 30–35.
    public static let goodDistance = 0.14...0.26

    /// Separación mínima entre vistas: menos que en el modo manual libre (20°), porque aquí se piden 12 por vuelta y a media
    /// altura con 20° habría que clavar el espaciado.
    public static let separationDegrees = 15.0

    /// Fotos que se piden a cada altura (según lo que se pueda rodear la pieza).
    public private(set) var goals: [DomeBand: Int]
    public private(set) var counts: [DomeBand: Int] = [:]
    public private(set) var lastDistance: Double?

    /// Por debajo de esta altura (m) una pieza no se puede mirar casi en horizontal: la cámara frontal está arriba del todo del
    /// teléfono, a unos 15 cm de su borde, y apoyado en la mesa mira por encima de la pieza.
    public static let lowestObject = 0.09
    /// Más lejos que esto (m) no es la pieza: es la habitación, o la cara al girar el teléfono para mirar la pantalla.
    public static let farthest = 0.5
    /// Inclinación (grados) a partir de la cual la cámara mira hacia arriba: ahí tampoco está la pieza.
    public static let highestLook = 12.0

    public init(reach: CaptureDome.Reach = .full, objectHeight: Double? = nil) {
        goals = switch reach {
        case .full: [.low: 12, .mid: 12, .high: 6]
        case .half: [.low: 7, .mid: 7, .high: 4]
        case .front: [.low: 5, .mid: 5, .high: 3]
        }
        if let objectHeight, objectHeight < Self.lowestObject { moveLowToMid() }
    }

    /// Las fotos bajas que faltan se piden a media altura (la mitad: ahí las vistas se solapan más).
    private mutating func moveLowToMid() {
        let missing = goals[.low, default: 0] - done(.low)
        goals[.low] = done(.low)
        goals[.mid, default: 0] += (missing + 1) / 2
    }

    /// Un rato sin conseguir ninguna foto baja: no se llega. Se sigue por la altura siguiente en vez de pedirlo para siempre.
    /// Las otras alturas siempre se pueden alcanzar.
    @discardableResult
    public mutating func giveUpLow() -> Bool {
        guard currentBand == .low else { return false }
        moveLowToMid()
        return true
    }

    /// Altura de una foto por la inclinación de la cámara (negativa = mirando hacia abajo).
    public static func band(elevationDegrees e: Double) -> DomeBand {
        e > RingFollower.lowMidBoundary ? .low : e > RingFollower.midHighBoundary ? .mid : .high
    }

    public mutating func record(elevationDegrees: Double, distance: Double?) {
        counts[Self.band(elevationDegrees: elevationDegrees), default: 0] += 1
        lastDistance = distance
    }

    public func done(_ band: DomeBand) -> Int { min(counts[band, default: 0], goals[band, default: 0]) }
    public var total: Int { goals.values.reduce(0, +) }
    /// Lo hecho que cuenta (las fotos de más a una altura no sustituyen a las que faltan en otra).
    public var completed: Int { DomeBand.allCases.map(done).reduce(0, +) }
    public var isComplete: Bool { completed >= total }
    /// Altura que toca ahora: de abajo arriba.
    public var currentBand: DomeBand? { DomeBand.allCases.first { done($0) < goals[$0, default: 0] } }

    public enum Advice: Sendable, Equatable {
        case closer, farther
        case higher(DomeBand), lower(DomeBand)
        case keepGoing(DomeBand, remaining: Int)
        case complete
    }

    /// Qué decir ahora con el teléfono a esta inclinación.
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
    /// Frase corta para la voz (y para la pantalla).
    public var spoken: String {
        switch self {
        case .closer: "Acércate un poco"
        case .farther: "Aléjate un poco"
        case .higher(.high): "Sube más: mira la pieza desde arriba"
        case .higher: "Sube un poco y mira hacia abajo"
        case .lower: "Baja un poco"
        case .keepGoing(_, let n): n == 1 ? "Sigue rodeando: falta una a esta altura" : "Sigue rodeando: faltan \(n) a esta altura"
        case .complete: "Listo, ya puedes girar el teléfono"
        }
    }
}

extension DepthEncoding {
    /// Distancia a la pieza (m) en un mapa de profundidad de la frontal: lo más cercano del centro de la imagen (percentil
    /// 25 de los píxeles válidos del 40 % central). `nil` si apenas hay datos.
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

/// ¿Está la hoja impresa a su tamaño? ARKit mide en metros dónde caen los códigos: si salen más juntos de lo que dicen
/// las medidas de la hoja, la impresora la encogió (un A4 «ajustado» a Carta sale al 94 % y todo el escaneo, un 6 % grande).
public struct SheetSizeCheck: Sendable, Equatable {
    /// ARKit falla un 1–3 % en distancias cortas: por debajo de esto no se dice nada.
    public static let tolerance = 0.04
    public static let minimumReadings = 5

    public enum Verdict: Sendable, Equatable {
        case measuring
        case matches
        /// Tamaño real respecto a las medidas de la hoja (0,94 = encogida un 6 %).
        case wrongSize(Double)
    }

    public private(set) var readings: [Double] = []

    public init() {}

    /// Una lectura: dónde están los códigos en el mundo (m). `nominal`: centros en mm con las medidas que el usuario dio.
    public mutating func add(world: [Int: SIMD3<Double>], nominal: [Int: SIMD2<Double>]) {
        let ids = world.keys.filter { nominal[$0] != nil }.sorted()
        var ratios: [Double] = []
        for (i, a) in ids.enumerated() {
            for b in ids[(i + 1)...] {
                let expected = simd_distance(nominal[a]!, nominal[b]!) / 1000
                // Los códigos juntos dan medidas ruidosas: solo parejas separadas.
                guard expected > 0.1 else { continue }
                ratios.append(simd_distance(world[a]!, world[b]!) / expected)
            }
        }
        guard !ratios.isEmpty else { return }
        ratios.sort()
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

/// Cómo se ve la pieza antes de empezar: cuántos puntos de textura encuentra ARKit en ella y con qué luz.
public struct PartAppearance: Sendable, Equatable {
    /// Puntos de ARKit dentro de la silueta en un fotograma.
    public var features: Int
    /// Brillo mediano de la pieza (0…1).
    public var brightness: Double

    public init(features: Int, brightness: Double) {
        self.features = features
        self.brightness = brightness
    }

    public var isDark: Bool { brightness < 0.18 }
    public var isPlain: Bool { features < 12 }

    /// La pasada TrueDepth aporta cuando las fotos no bastan: pieza oscura o lisa (soplador real: 194 puntos de textura
    /// frente a 3017 del bote), o sin la hoja (da la escala). Con una cúpula completa de una pieza con dibujo apenas cambia.
    public static func frontPassReason(_ part: PartAppearance?, hasSheet: Bool) -> String? {
        if let part, part.isDark, part.isPlain { return "La pieza es oscura y lisa: las fotos solas pueden quedarse cortas" }
        if let part, part.isPlain { return "La pieza es lisa: las fotos encuentran pocos puntos en ella" }
        if let part, part.isDark { return "La pieza es oscura: la profundidad infrarroja ayuda" }
        if !hasSheet { return "Sin la hoja, da una segunda medida de la escala" }
        return nil
    }

    public var advice: String? {
        isPlain ? "Pieza \(isDark ? "oscura y " : "")lisa: unos trocitos de cinta con dibujo, o spray mate, mejoran mucho el modelo"
            : isDark ? "Pieza oscura: ponle más luz" : nil
    }
}

/// La exposición de una foto frente a la que se bloqueó. En un escaneo TrueDepth real se perdió el bloqueo y 100 fotos
/// salieron a 1/24 s con el ISO cambiando, sin avisar.
public enum ExposureLock {
    public static func holds(lockedSeconds: Double, photoSeconds: Double) -> Bool {
        guard lockedSeconds > 0, photoSeconds > 0 else { return true }
        return abs(log2(photoSeconds / lockedSeconds)) < 0.4 // un tercio de paso
    }
}

/// Lo que conviene repetir antes de mover la pieza o recogerla.
public struct CaptureReview: Sendable, Equatable {
    public enum Issue: Sendable, Equatable {
        case blurry(targets: [Int])
        case skipped(Int)
        /// La hoja (con la pieza encima) se movió durante la pasada, en mm.
        case moved(Double)
        case exposureLost(Int)
        case frontIncomplete(done: Int, total: Int)
    }

    public var issues: [Issue]

    /// - Parameter shift: cuánto se movió la hoja entre el principio y el final (m y grados).
    public init(blurry: [Int] = [], skipped: Int = 0, shift: (meters: Double, degrees: Double)? = nil, exposureLost: Int = 0,
                front: FrontPassGuide? = nil) {
        var out: [Issue] = []
        // Colocar la hoja con ARKit baila unos milímetros: solo cuenta un movimiento claro.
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
        case .blurry(let t): t.count == 1 ? "1 foto salió movida" : "\(t.count) fotos salieron movidas"
        case .skipped(let n): "\(n) \(n == 1 ? "punto saltado" : "puntos saltados")"
        case .moved(let mm): String(format: "La hoja se movió unos %.0f mm durante el escaneo: conviene repetirlo", mm)
        case .exposureLost(let n): "\(n) \(n == 1 ? "foto salió" : "fotos salieron") con otra exposición"
        case .frontIncomplete(let done, let total): "TrueDepth: \(done) de \(total) fotos"
        }
    }
}
