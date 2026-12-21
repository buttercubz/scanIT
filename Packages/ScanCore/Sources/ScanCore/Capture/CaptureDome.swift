import Foundation
import simd

// MARK: - Cúpula de puntos

/// Altura de un anillo de la cúpula.
public enum DomeBand: Int, Codable, Sendable, CaseIterable, Comparable {
    case low = 0, mid, high

    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }

    public var displayName: String {
        switch self {
        case .low: "Bajo"
        case .mid: "Medio"
        case .high: "Alto"
        }
    }

    /// Anillo equivalente en el manifest (lo usan la cobertura y la curación del Mac).
    public func ring(flipped: Bool) -> CaptureRing {
        if flipped { return .flipped }
        switch self {
        case .low: return .low
        case .mid: return .mid
        case .high: return .high
        }
    }
}

/// Un punto de vista de la cúpula: desde dónde hay que fotografiar la pieza.
public struct DomeTarget: Codable, Sendable, Equatable, Identifiable, Hashable {
    public var id: Int
    public var band: DomeBand
    /// Rumbo alrededor de la pieza, [0, 360). Crece hacia la derecha de quien mira la pieza.
    public var azimuthDegrees: Double
    /// Altura del punto de vista sobre el horizonte del centro de la pieza.
    public var elevationDegrees: Double
}

/// Dirección desde el centro de la pieza hasta la cámara.
public struct ViewDirection: Sendable, Equatable {
    public var azimuthDegrees: Double
    public var elevationDegrees: Double
    /// Distancia cámara–centro (m).
    public var distance: Double
}

/// Cúpula de puntos de vista alrededor de la pieza, como los puntos de una foto esférica pero mirando hacia dentro.
///
/// Normal: 24 puntos a 10°, 24 a 35° y 12 a 62° (60 fotos). Pieza volteada: 16 a 12° y 12 a 40° (28 fotos), para la
/// base. Con 15° entre vecinos en el mismo anillo, cada foto se solapa de sobra con las de al lado.
public struct CaptureDome: Sendable, Equatable {
    public let flipped: Bool
    public let targets: [DomeTarget]

    public static func standard(flipped: Bool = false) -> CaptureDome {
        let layout: [(DomeBand, Double, Int)] = flipped
            ? [(.low, 12, 16), (.mid, 40, 12)]
            // El anillo bajo a 18° (antes 10°: el teléfono casi a ras de mesa obligaba a agacharse); sigue viendo los
            // laterales enteros, y la base se fotografía volteando la pieza.
            : [(.low, 18, 24), (.mid, 38, 24), (.high, 62, 12)]
        var targets: [DomeTarget] = []
        for (band, elevation, count) in layout {
            // Los anillos alternos se desplazan medio paso: los huecos de uno quedan cubiertos por el siguiente.
            let offset = band == .mid ? 180.0 / Double(count) : 0
            for k in 0..<count {
                targets.append(DomeTarget(id: targets.count, band: band,
                                          azimuthDegrees: (Double(k) * 360 / Double(count) + offset).truncatingRemainder(dividingBy: 360),
                                          elevationDegrees: elevation))
            }
        }
        return CaptureDome(flipped: flipped, targets: targets)
    }

    /// Por id (no por posición: en una cúpula girada o parcial los ids son los de la cúpula entera).
    public func target(_ id: Int) -> DomeTarget? { targets.first { $0.id == id } }

    /// Una cúpula con solo algunos puntos, girados en rumbo: lo que falta de una pasada después de girar la pieza
    /// (media vuelta = 180°) para fotografiarlo desde el mismo sitio. Los ids siguen siendo los de la cúpula entera
    /// (antes se renumeraban y los visores pintaban cada foto en otro punto).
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

    // MARK: Captura sin rodear la pieza (girándola en el sitio)

    /// Hasta dónde se puede rodear la pieza donde está (un escritorio contra la pared, una mesa en una esquina…).
    /// Lo que no se alcanza se fotografía girando la pieza sobre la mesa entre pasadas, desde el mismo sitio.
    public enum Reach: String, Codable, Sendable, CaseIterable {
        /// Se puede dar la vuelta entera: una sola pasada.
        case full
        /// Media vuelta: dos giros de 180°.
        case half
        /// Solo desde delante: tres giros de 120°.
        case front

        public var displayName: String {
            switch self {
            case .full: "Vuelta entera"
            case .half: "Media vuelta"
            case .front: "Solo de frente"
            }
        }

        /// Cuánto se gira la pieza entre pasadas.
        public var stepDegrees: Double {
            switch self {
            case .full: 360
            case .half: 180
            case .front: 120
            }
        }

        /// Arco de rumbos que se fotografía en cada pasada: el giro más 30° de solape (la pieza nunca se gira exacta).
        public var arcDegrees: Double { self == .full ? 360 : stepDegrees + 30 }
    }

    /// Los puntos pendientes que, con la pieza girada `partRotation` grados respecto a la primera pasada, quedan en el
    /// arco alcanzable (centrado en el rumbo `userAzimuth` desde el que se fotografía, en el mundo de ARKit). Se devuelven
    /// en rumbos del mundo y con los ids de la cúpula entera (los de la pieza): así se sabe qué falta de la pieza entera.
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

    /// Banda cuyo anillo está más cerca de una elevación.
    public func band(nearestTo elevation: Double) -> DomeBand {
        bands.min { a, b in
            abs((targets(in: a).first?.elevationDegrees ?? 0) - elevation) < abs((targets(in: b).first?.elevationDegrees ?? 0) - elevation)
        } ?? .low
    }

    // MARK: Geometría

    public static func direction(camera: SIMD3<Double>, center: SIMD3<Double>) -> ViewDirection {
        let d = camera - center
        let horizontal = (d.x * d.x + d.z * d.z).squareRoot()
        var azimuth = atan2(d.x, d.z) * 180 / .pi
        if azimuth < 0 { azimuth += 360 }
        return ViewDirection(azimuthDegrees: azimuth, elevationDegrees: atan2(d.y, horizontal) * 180 / .pi, distance: simd_length(d))
    }

    /// Ángulo entre dos direcciones (círculo máximo), en grados.
    public static func angularDistance(_ az1: Double, _ el1: Double, _ az2: Double, _ el2: Double) -> Double {
        let r = Double.pi / 180
        let dLat = (el2 - el1) * r, dLon = (az2 - az1) * r
        let a = sin(dLat / 2) * sin(dLat / 2) + cos(el1 * r) * cos(el2 * r) * sin(dLon / 2) * sin(dLon / 2)
        return 2 * atan2(a.squareRoot(), (1 - a).squareRoot()) / r
    }

    /// Diferencia de rumbo con signo, en (−180, 180]: positiva = el destino está a la derecha.
    public static func signedAzimuthDelta(from a: Double, to b: Double) -> Double {
        var d = (b - a).truncatingRemainder(dividingBy: 360)
        if d > 180 { d -= 360 }
        if d <= -180 { d += 360 }
        return d
    }

    /// Punto pendiente más cercano a una dirección.
    public func nearest(to view: ViewDirection, excluding captured: Set<Int>) -> (target: DomeTarget, degrees: Double)? {
        targets.lazy.filter { !captured.contains($0.id) }
            .map { ($0, Self.angularDistance(view.azimuthDegrees, view.elevationDegrees, $0.azimuthDegrees, $0.elevationDegrees)) }
            .min { $0.1 < $1.1 }
    }

    /// Siguiente punto sugerido: el más cercano en rumbo dentro del anillo en el que ya se está; si ese anillo está
    /// completo, el anillo pendiente más bajo (de abajo arriba, como se rodea una pieza).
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

// MARK: - Disparo guiado

/// Decide cuándo disparar solo en la captura guiada y qué decirle al usuario mientras tanto.
///
/// Dispara cuando la cámara está sobre un punto pendiente de la cúpula, la pieza está en el centro de la imagen,
/// la distancia es la de siempre y el teléfono lleva un instante quieto. No toca la cámara: recibe poses y
/// devuelve decisiones (se prueba sin dispositivo).
public struct GuidedShutter: Sendable {
    public struct Configuration: Sendable, Equatable {
        /// Radio angular de cada punto de la cúpula (los puntos están a 15° en los anillos: 11° deja acertar sin
        /// precisión de cirujano y cada punto sigue teniendo su foto).
        public var captureRadiusDegrees = 11.0
        /// Cuánto puede apartarse la pieza del centro de la imagen.
        public var maxAimErrorDegrees = 14.0
        /// Quietud exigida, como velocidad de la imagen (°/s): el giro del teléfono más su desplazamiento visto desde
        /// la pieza (moverse 1 cm/s a 30 cm equivale a girar ~1,9 °/s). `limitMotionBlur` la ajusta a la exposición.
        public var maxImageMotion = 22.0
        /// Quietud antes de disparar. La nitidez de cada foto se comprueba después (una movida se repite), así que no
        /// hace falta esperar tanto.
        public var steadySeconds = 0.15
        /// La velocidad se mide contra los fotogramas de hace `motionBaseline`…`motionWindow` s y se toma la mediana:
        /// un movimiento real aparece en todas las parejas y el temblor de la pose de ARKit no impide disparar.
        public var minimumInterval = 0.6
        /// Distancia aceptada respecto a la de la primera foto (relativa). Antes 0,6–1,7: en las capturas reales la focal
        /// que da ARKit cambiaba un 3 % entre la foto más cercana y la más lejana (al reenfocar, la lente «respira»:
        /// −1 % cada 10 cm a 20–45 cm), quince veces la precisión de la hoja. Con 0,8–1,25 queda en ~1,2–1,6 %.
        public var distanceRange = 0.8...1.25
        /// Distancia buena para el tamaño de la pieza (m): la primera foto se pide cerca de ella (después manda la de esa
        /// foto). `nil` = cualquiera.
        public var preferredDistance: Double?
        /// Más cerca no enfoca el iPhone (m).
        public var minimumDistance: Double?
        public var motionWindow = 0.3
        public var motionBaseline = 0.1

        public init() {}

        /// Velocidad de imagen máxima para que una foto con exposición `exposureSeconds` no se mueva más de
        /// `blurPixels` píxeles (con la focal `focalPixels` de la foto). Entre 6 y 22 °/s: por debajo, a pulso
        /// no habría manera de disparar; por encima, sobra.
        public mutating func limitMotionBlur(exposureSeconds: Double, focalPixels: Double, blurPixels: Double = 4) {
            guard exposureSeconds > 0, focalPixels > 0 else { return }
            let degreesPerSecond = blurPixels / (focalPixels * exposureSeconds) * 180 / .pi
            maxImageMotion = min(22, max(6, degreesPerSecond))
        }
    }

    public struct Frame: Sendable, Equatable {
        public var time: TimeInterval
        public var cameraPosition: SIMD3<Double>
        /// Eje óptico unitario.
        public var cameraForward: SIMD3<Double>
        public var trackingNormal: Bool
        /// Hay una foto en curso o la cámara no está lista.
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
        /// Más cerca de lo que enfoca la cámara.
        case tooCloseToFocus
        case slowDown
        /// Sobre un punto: falta quedarse quieto (progreso 0…1).
        case holdSteady(Double)
        /// Hacia el siguiente punto: rumbo (+ = rodear hacia la derecha) y altura (+ = subir), en grados.
        case move(horizontal: Double, vertical: Double)
        case complete
    }

    public struct Decision: Sendable, Equatable {
        /// Punto a fotografiar ahora mismo (dispara).
        public var fire: DomeTarget?
        public var hint: Hint
        public var next: DomeTarget?
        public var view: ViewDirection
        /// Ángulo entre el eje óptico y la dirección a la pieza.
        public var aimErrorDegrees: Double
    }

    public var configuration: Configuration
    public let dome: CaptureDome
    public var center: SIMD3<Double>
    public private(set) var captured: Set<Int> = []
    /// Distancia de la primera foto: el resto se pide parecido para que la pieza salga del mismo tamaño.
    public private(set) var referenceDistance: Double?

    /// Fotogramas recientes (últimos ~0,35 s) para medir la velocidad.
    private var history: [Frame] = []
    /// Velocidad de la imagen (°/s) en la última ventana.
    public private(set) var imageMotion = 0.0
    private var steadySince: TimeInterval?
    private var lastFire: TimeInterval = -.infinity

    /// `referenceDistance`: la de las pasadas anteriores (girar o voltear la pieza), para que todas las fotos de la
    /// sesión se hagan a la misma distancia y con el mismo enfoque.
    public init(dome: CaptureDome, center: SIMD3<Double>, captured: Set<Int> = [], configuration: Configuration = .init(),
                referenceDistance: Double? = nil) {
        self.dome = dome
        self.center = center
        self.captured = captured
        self.configuration = configuration
        self.referenceDistance = referenceDistance
    }

    /// Puntos a los que no se llega (pieza contra la pared, sin sitio para rodearla): no se piden. Si aun así se pasa por
    /// ellos, se fotografían igual.
    public private(set) var skipped: Set<Int> = []

    public var isComplete: Bool { dome.targets.allSatisfy { captured.contains($0.id) || skipped.contains($0.id) } }

    /// Lo pendiente de verdad (ni fotografiado ni saltado).
    public var pending: [DomeTarget] { dome.targets.filter { !captured.contains($0.id) && !skipped.contains($0.id) } }

    public mutating func skip(_ ids: Set<Int>) {
        skipped.formUnion(ids.subtracting(captured))
    }

    /// Los puntos pendientes de un lado (todas las alturas) en ±`halfWidth` grados de rumbo.
    public func side(around azimuth: Double, halfWidth: Double = 60) -> Set<Int> {
        Set(pending.filter { abs(CaptureDome.signedAzimuthDelta(from: azimuth, to: $0.azimuthDegrees)) <= halfWidth }.map(\.id))
    }

    /// La foto de `target` se guardó bien.
    public mutating func markCaptured(_ target: Int, distance: Double) {
        captured.insert(target)
        skipped.remove(target)
        if referenceDistance == nil { referenceDistance = distance }
    }

    /// Puntos ya hechos que hay que repetir (la foto salió movida): vuelven a estar pendientes.
    public mutating func reopen(_ ids: some Sequence<Int>) {
        captured.subtract(ids)
        steadySince = nil
    }

    /// Un disparo no sirvió (movido): el punto sigue pendiente y se exige otra vez quietud.
    public mutating func shotRejected() { steadySince = nil }

    public mutating func update(_ frame: Frame) -> Decision {
        let view = CaptureDome.direction(camera: frame.cameraPosition, center: center)
        let toCenter = simd_normalize(center - frame.cameraPosition)
        let aimError = acos(max(-1, min(1, simd_dot(simd_normalize(frame.cameraForward), toCenter)))) * 180 / .pi
        let next = dome.next(from: view, excluding: captured.union(skipped))

        // Velocidad de la imagen (giro + desplazamiento visto desde la pieza): mediana contra los fotogramas recientes.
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
            // Sin foto todavía, más estricto: esa primera distancia es la que se pedirá en todas.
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

// MARK: - A qué distancia fotografiar

/// Distancia y tamaño de la pieza: que llene buena parte de la foto sin acercarse más de lo que enfoca el iPhone.
public enum CaptureFraming {
    public enum Size: String, Sendable, Equatable {
        case small, medium, large

        public var displayName: String {
            switch self {
            case .small: "pequeña"
            case .medium: "mediana"
            case .large: "grande"
            }
        }
    }

    /// Radio de la esfera que envuelve la pieza (m).
    public static func enclosingRadius(radius: Double, height: Double) -> Double { (radius * radius + height * height / 4).squareRoot() }

    public static func size(radius: Double, height: Double) -> Size {
        let r = enclosingRadius(radius: radius, height: height)
        return r < 0.04 ? .small : r > 0.2 ? .large : .medium
    }

    /// Distancia a la que la pieza (su esfera envolvente) ocupa `fill` del lado corto de la foto, sin bajar de
    /// `minimumFocus` × 1,1. `fieldOfView`: campo de visión del lado corto (rad).
    public static func preferredDistance(radius: Double, height: Double, fieldOfView: Double, fill: Double = 0.6,
                                         minimumFocus: Double? = nil) -> Double {
        let r = enclosingRadius(radius: radius, height: height)
        let d = r / tan(max(0.05, fill * fieldOfView / 2))
        return max(d, (minimumFocus ?? 0) * 1.1, 0.1)
    }

    /// Fracción del lado corto que ocupa la pieza a `distance`.
    public static func fill(radius: Double, height: Double, distance: Double, fieldOfView: Double) -> Double {
        let r = enclosingRadius(radius: radius, height: height)
        return 2 * atan(r / max(distance, 1e-3)) / fieldOfView
    }
}

// MARK: - Dónde está la pieza

/// Centro y tamaño de la pieza a partir de lo que ve ARKit.
public enum ObjectLocator {
    public struct Estimate: Sendable, Equatable {
        public var center: SIMD3<Double>
        /// Radio horizontal (m).
        public var radius: Double
        /// Altura sobre la mesa (m).
        public var height: Double
        public var tableHeight: Double?

        public init(center: SIMD3<Double>, radius: Double, height: Double, tableHeight: Double?) {
            self.center = center
            self.radius = radius
            self.height = height
            self.tableHeight = tableHeight
        }
    }

    /// A partir de puntos 3D de la pieza (los puntos característicos de ARKit que caen dentro de la máscara de Vision).
    /// Robusto a puntos sueltos: medianas y percentiles, no extremos.
    public static func estimate(points: [SIMD3<Double>], tableHeight: Double?) -> Estimate? {
        guard points.count >= 6 else { return nil }
        let cx = percentile(points.map(\.x).sorted(), 0.5), cz = percentile(points.map(\.z).sorted(), 0.5)
        func radial(_ p: SIMD3<Double>) -> Double { ((p.x - cx) * (p.x - cx) + (p.z - cz) * (p.z - cz)).squareRoot() }
        // Fuera los puntos lejos del grupo central en planta (fondo que se coló en la máscara): sesgarían la altura.
        let typical = percentile(points.map(radial).sorted(), 0.5)
        let kept = points.filter { radial($0) <= max(3 * typical, 0.02) }
        guard kept.count >= 6 else { return nil }
        let ys = kept.map(\.y).sorted()
        let bottom = tableHeight ?? percentile(ys, 0.05)
        let top = max(percentile(ys, 0.95), bottom + 0.01)
        let radius = max(0.01, percentile(kept.map(radial).sorted(), 0.85))
        return Estimate(center: SIMD3(cx, (bottom + top) / 2, cz), radius: radius, height: top - bottom, tableHeight: tableHeight)
    }

    /// Sin puntos suficientes: el rayo del centro de la máscara contra el plano de la mesa da la base, y el tamaño de la
    /// máscara en la imagen (fracción del campo de visión) da el tamaño.
    public static func estimate(rayOrigin: SIMD3<Double>, rayDirection: SIMD3<Double>, tableHeight: Double,
                                maskWidthRadians: Double, maskHeightRadians: Double) -> Estimate? {
        guard let hit = intersect(origin: rayOrigin, direction: rayDirection, planeHeight: tableHeight) else { return nil }
        let distance = simd_length(hit - rayOrigin)
        let width = 2 * distance * tan(maskWidthRadians / 2)
        let height = max(0.01, 2 * distance * tan(maskHeightRadians / 2))
        // El rayo del centro de la silueta toca la mesa detrás de la base: se adelanta medio ancho hacia la cámara.
        var horizontal = rayOrigin - hit
        horizontal.y = 0
        let base = simd_length(horizontal) > 1e-6 ? hit + simd_normalize(horizontal) * (width / 2) : hit
        return Estimate(center: SIMD3(base.x, tableHeight + height / 2, base.z), radius: max(0.01, width / 2), height: height,
                        tableHeight: tableHeight)
    }

    /// Intersección de un rayo con el plano horizontal `y = planeHeight` (solo hacia delante).
    public static func intersect(origin: SIMD3<Double>, direction: SIMD3<Double>, planeHeight: Double) -> SIMD3<Double>? {
        guard abs(direction.y) > 1e-6 else { return nil }
        let t = (planeHeight - origin.y) / direction.y
        return t > 0 ? origin + direction * t : nil
    }

    /// Punto más cercano (mínimos cuadrados) a un haz de rayos: dónde se cruzan los ejes ópticos de las fotos, que es
    /// el centro de la pieza si se la ha ido apuntando. `nil` si los rayos son casi paralelos.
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

    /// Centro afinado con los ejes ópticos de las fotos ya hechas, si están bien repartidas (≥ 45° de rumbo) y el
    /// resultado no se va lejos del estimado inicial (la pieza no se mueve).
    public static func refinedCenter(initial: SIMD3<Double>, rays: [(origin: SIMD3<Double>, direction: SIMD3<Double>)]) -> SIMD3<Double>? {
        guard rays.count >= 6 else { return nil }
        let azimuths = rays.map { CaptureDome.direction(camera: $0.origin, center: initial).azimuthDegrees }
        var spread = 0.0
        for a in azimuths { for b in azimuths { spread = max(spread, abs(CaptureDome.signedAzimuthDelta(from: a, to: b))) } }
        guard spread >= 45, let p = closestPoint(toRays: rays) else { return nil }
        let typical = rays.map { simd_length($0.origin - initial) }.sorted()[rays.count / 2]
        return simd_length(p - initial) <= 0.35 * typical ? p : nil
    }

    static func percentile(_ sorted: [Double], _ q: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let i = min(sorted.count - 1, max(0, Int((Double(sorted.count - 1) * q).rounded())))
        return sorted[i]
    }
}
