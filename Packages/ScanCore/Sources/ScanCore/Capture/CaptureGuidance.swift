import Foundation
import simd

/// Rumbo y elevación de la cámara trasera a partir de la actitud de CoreMotion.
///
/// No se usan los ángulos de Euler de `CMAttitude` (`yaw`): con el iPhone en vertical, que es justo como se
/// sostiene para el anillo bajo, el cabeceo vale ±90° y la guiñada queda indeterminada (bloqueo de cardán).
/// Aquí el rumbo sale de proyectar sobre el suelo el eje óptico y el borde superior del teléfono, que juntos
/// siempre dan una dirección horizontal bien definida, mire la cámara al horizonte o en picado.
public enum DeviceHeading {
    public struct Result: Sendable, Equatable {
        /// Rumbo en grados [0, 360) sobre el plano horizontal, respecto al eje X del marco de referencia.
        public var headingDegrees: Double
        /// Elevación del eje óptico sobre el horizonte (negativo = picado).
        public var elevationDegrees: Double
    }

    /// - Parameters:
    ///   - rows: filas de `CMAttitude.rotationMatrix` ((m11, m12, m13), (m21, m22, m23), (m31, m32, m33)),
    ///     con un marco de referencia de Z vertical (`xArbitraryZVertical`).
    ///   - gravity: `CMDeviceMotion.gravity` en el marco del dispositivo. Sirve para la elevación y para saber
    ///     en qué sentido transforma la matriz (referencia → dispositivo o al revés) sin depender de la convención.
    ///   - frontCamera: se fotografía con la cámara frontal (TrueDepth), que mira por el lado de la pantalla: sin esto,
    ///     con la pantalla hacia la pieza la inclinación saldría al revés (mirar en picado contaría como mirar hacia arriba).
    public static func compute(rows: (SIMD3<Double>, SIMD3<Double>, SIMD3<Double>), gravity: SIMD3<Double>,
                               frontCamera: Bool = false) -> Result? {
        let gLength = simd_length(gravity)
        guard gLength > 1e-6 else { return nil }
        let g = gravity / gLength
        // Gravedad en el marco de referencia: (0, 0, −1). Si la matriz lleva referencia → dispositivo,
        // g = −(tercera columna); si lleva dispositivo → referencia, g = −(tercera fila).
        let column3 = SIMD3(rows.0.z, rows.1.z, rows.2.z)
        let row3 = rows.2
        let referenceToDevice = simd_dot(-column3, g) >= simd_dot(-row3, g)
        // Ejes Y (borde superior) y Z (sale de la pantalla) del dispositivo, en el marco de referencia.
        let top: SIMD3<Double>, screen: SIMD3<Double>
        if referenceToDevice {
            top = rows.1
            screen = rows.2
        } else {
            top = SIMD3(rows.0.y, rows.1.y, rows.2.y)
            screen = SIMD3(rows.0.z, rows.1.z, rows.2.z)
        }
        let camera = frontCamera ? screen : -screen // la trasera mira por −Z; la frontal, por +Z
        let sinElevation = max(-1, min(1, camera.z))
        let cosElevation = (1 - sinElevation * sinElevation).squareRoot()
        // En picado, el borde superior apunta hacia delante; mirando hacia arriba, hacia atrás.
        let forward = SIMD2(camera.x, camera.y) * cosElevation + SIMD2(top.x, top.y) * -sinElevation
        guard simd_length(forward) > 1e-6 else { return nil }
        var heading = atan2(forward.y, forward.x) * 180 / .pi
        if heading < 0 { heading += 360 }
        return Result(headingDegrees: heading >= 360 ? 0 : heading, elevationDegrees: asin(sinElevation) * 180 / .pi)
    }

    /// Diferencia de rumbo `heading − reference` normalizada a [0, 360).
    public static func relative(_ heading: Double, to reference: Double) -> Double {
        let d = (heading - reference).truncatingRemainder(dividingBy: 360)
        return d < 0 ? d + 360 : d
    }

    /// Sector de 0 a `count − 1` que contiene un rumbo relativo.
    public static func sector(of relativeDegrees: Double, count: Int) -> Int {
        guard count > 0 else { return 0 }
        let step = 360.0 / Double(count)
        return min(count - 1, max(0, Int(relative(relativeDegrees, to: 0) / step)))
    }
}

/// Disparo libre (modo manual con TrueDepth): sin anillos ni sectores, cada foto nueva tiene que mirar la pieza desde una
/// dirección a más de `minimumSeparationDegrees` de todas las anteriores. Se pasa el teléfono alrededor de la pieza,
/// parándose un momento en cada vista, y dispara solo; quedarse quieto donde ya hay foto no repite.
public enum FreeViews {
    /// 20°: unas 60 vistas cubren la media esfera de arriba, como la cúpula guiada, y vecinas que se solapan de sobra.
    public static let minimumSeparationDegrees = 20.0

    /// Dirección de vista (unitaria) para un rumbo relativo y una elevación, en grados.
    public static func direction(yawDegrees: Double, elevationDegrees: Double) -> SIMD3<Double> {
        let y = yawDegrees * .pi / 180, e = elevationDegrees * .pi / 180
        return SIMD3(cos(e) * cos(y), cos(e) * sin(y), sin(e))
    }

    /// Ángulo en grados hasta la vista más cercana; `nil` si aún no hay ninguna.
    public static func nearestSeparationDegrees(from d: SIMD3<Double>, to views: [SIMD3<Double>]) -> Double? {
        guard let best = views.map({ simd_dot($0, d) }).max() else { return nil }
        return acos(max(-1, min(1, best))) * 180 / .pi
    }

    /// La dirección `d` aún no tiene foto: está a más de `minimumSeparationDegrees` de todas.
    public static func isNew(_ d: SIMD3<Double>, among views: [SIMD3<Double>], minimumSeparationDegrees: Double = minimumSeparationDegrees) -> Bool {
        (nearestSeparationDegrees(from: d, to: views) ?? .infinity) >= minimumSeparationDegrees
    }
}

/// Disparo automático: dispara solo cuando el teléfono está quieto y la dirección actual aún no tiene foto.
/// Así se recorre un anillo sin tocar la pantalla (cada toque mueve el teléfono y es una fuente de fotos movidas).
public struct AutoShutter: Sendable {
    public struct Configuration: Sendable, Equatable {
        /// Velocidad angular máxima (rad/s) para considerar el teléfono quieto.
        public var maxRotationRate = 0.10
        /// Aceleración del usuario máxima (g).
        public var maxAcceleration = 0.05
        /// Tiempo que debe llevar quieto antes de disparar.
        public var steadySeconds = 0.35
        /// Separación mínima entre disparos automáticos.
        public var minimumInterval = 1.0

        public init() {}

        /// Giro máximo para que una foto con exposición `exposureSeconds` no se mueva más de `blurPixels` píxeles con la
        /// focal `focalPixels` de la foto (a 48 MP, 8 px equivalen a 4 px a 12 MP). Entre 0,04 y 0,10 rad/s.
        public mutating func limitMotionBlur(exposureSeconds: Double, focalPixels: Double, blurPixels: Double = 8) {
            guard exposureSeconds > 0, focalPixels > 0 else { return }
            maxRotationRate = min(0.10, max(0.04, blurPixels / (focalPixels * exposureSeconds)))
        }

        /// Disparo libre (TrueDepth): el teléfono se sostiene al revés y sin ver la pantalla, y con el límite normal
        /// (≈ 4°/s durante 0,35 s a 1/24 s) tardaba de 13 a 60 s por foto. Aquí manda solo la nitidez: el giro que deja
        /// la foto con menos de `blurPixels` de trepidación, hasta 0,25 rad/s, con un pulso más breve y algo más de
        /// aceleración. Sin exposición conocida (antes de la primera foto), 0,15 rad/s.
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
        /// Sector actual del anillo; `nil` si aún no hay rumbo de referencia.
        public var sector: Int?
        public var sectorCovered: Bool
        /// Hay una captura en curso o la cámara no está lista.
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
    /// Sector del último disparo: evita repetirlo mientras la foto aún no figura en el manifest.
    private var lastFiredSector: Int?

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
    }

    /// Fracción (0…1) del tiempo de espera ya cumplido; útil para dibujar un anillo de progreso.
    public func steadiness(at time: TimeInterval) -> Double {
        guard let steadySince else { return 0 }
        return max(0, min(1, (time - steadySince) / configuration.steadySeconds))
    }

    /// Devuelve `true` cuando toca disparar.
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

    /// Olvida el último sector disparado (p. ej. si la foto se descartó por movida y hay que repetirla).
    public mutating func allowRetry() { lastFiredSector = nil }
}


/// Anillo según la inclinación del teléfono en el modo manual, con histéresis: el anillo marcado coincide con lo que
/// de verdad se está fotografiando sin tener que cambiarlo a mano, y no parpadea en el límite entre dos.
/// Solo mueve entre bajo, 45° y superior; «volteada» y «detalle» los elige el usuario.
public struct RingFollower: Sendable {
    /// Límites de inclinación (grados bajo el horizonte, la cámara mirando hacia abajo es negativa).
    public static let lowMidBoundary = -22.0
    public static let midHighBoundary = -57.0
    public var hysteresisDegrees = 5.0
    /// Tiempo que hay que sostener la nueva inclinación antes de cambiar.
    public var holdSeconds = 0.8

    private var candidate: CaptureRing?
    private var candidateSince: TimeInterval?

    public init() {}

    /// Anillo nominal para una inclinación, sin histéresis.
    public static func ring(forElevation e: Double) -> CaptureRing {
        e > lowMidBoundary ? .low : e > midHighBoundary ? .mid : .high
    }

    /// Devuelve el anillo al que cambiar, o `nil` si se queda en `current`.
    public mutating func update(elevation e: Double, time: TimeInterval, current: CaptureRing) -> CaptureRing? {
        guard [.low, .mid, .high].contains(current) else { candidate = nil; return nil }
        // Para salir del anillo actual hay que pasar el límite con margen.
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
