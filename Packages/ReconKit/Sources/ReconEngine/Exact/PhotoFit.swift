import Foundation
import ScanCore
import simd

/// Lo que se ajusta a las fotos: una superficie que se puede mover con parámetros (o ninguno, si es una malla).
public protocol FitSurface: Sendable {
    associatedtype Field: DistanceField
    var field: Field { get }
    var parameterCount: Int { get }
    /// Cuánto cambia la distancia en un punto por unidad de cada parámetro.
    func derivatives(_ p: SIMD3<Double>, value: Double, into out: inout [Double])
    /// Copia para un hilo (ver `DistanceField.independent`); sin `linear` no hacen falta las derivadas.
    func independent(linear: Bool) -> Self
}

extension FitSurface {
    public func independent(linear: Bool) -> Self { self }
}

public struct RigidSurface<Field: DistanceField>: FitSurface {
    public let field: Field
    public var parameterCount: Int { 0 }
    public init(_ field: Field) { self.field = field }
    public func derivatives(_ p: SIMD3<Double>, value: Double, into out: inout [Double]) {}
}

/// Un modelo de formas con los parámetros que se ajustan y, para cada uno, el modelo con ese parámetro un poco cambiado.
public struct ModelSurface: FitSurface {
    public let field: ShapeSolid
    /// Con cada parámetro un poco mayor y un poco menor. Hacen falta los dos lados: en una arista viva (y el contorno de una
    /// pieza facetada son casi todo aristas) el cambio hacia un solo lado sale sesgado, y el ajuste arrastraba todas las
    /// medidas a la vez.
    let moved: [(up: ShapeSolid, down: ShapeSolid)]
    let steps: [Double]
    public var parameterCount: Int { moved.count }

    public init(_ model: ShapeModel, names: [String], values: [String: Double]) throws {
        field = try ShapeSolid(model, parameters: values)
        var moved: [(ShapeSolid, ShapeSolid)] = [], steps: [Double] = []
        for name in names {
            func solid(_ d: Double) -> ShapeSolid? {
                var v = values
                v[name, default: 0] += d
                return try? ShapeSolid(model, parameters: v)
            }
            // En el límite de lo posible (un radio que llega a cero) queda un solo lado.
            let step = 0.01, up = solid(step), down = solid(-step)
            guard up != nil || down != nil else { throw ShapeError("el parámetro \(name) no se puede mover") }
            moved.append((up ?? field, down ?? field))
            steps.append(up != nil && down != nil ? 2 * step : step)
        }
        self.moved = moved
        self.steps = steps
    }

    private init(field: ShapeSolid, moved: [(up: ShapeSolid, down: ShapeSolid)], steps: [Double]) { (self.field, self.moved, self.steps) = (field, moved, steps) }

    public func independent(linear: Bool) -> ModelSurface {
        ModelSurface(field: field.independent(), moved: linear ? moved.map { ($0.up.independent(), $0.down.independent()) } : moved, steps: steps)
    }

    public func derivatives(_ p: SIMD3<Double>, value: Double, into out: inout [Double]) {
        for i in moved.indices { out[i] = (moved[i].up.value(p) - moved[i].down.value(p)) / steps[i] }
    }
}

/// Ajuste de una pieza, las cámaras y la hoja a lo que se ve en las fotos.
///
/// Por cada punto del contorno real de la pieza en una foto sale un rayo que, en la realidad, la roza. El error es la
/// distancia (mm) entre ese rayo y la superficie: negativa si el rayo atraviesa la pieza (sobra), positiva si pasa de
/// largo (falta). Se minimiza moviendo a la vez las medidas del modelo y un poco cada cámara; las esquinas de los códigos
/// de la hoja, si se ven, sujetan las cámaras. Los puntos muy desviados (una máscara que se comió un cable) no cuentan.
public enum PhotoFit {
    public struct Options: Sendable {
        public var iterations = 24
        public var moveCameras = true
        public var useSheet = true
        /// Error (mm) a partir del cual un punto deja de contar, al empezar y al terminar.
        public var startTolerance = 6.0
        public var endTolerance = 1.0
        /// Cuánto se puede haber equivocado RealityKit en cada cámara.
        public var cameraTurn = 0.01
        public var cameraShift = 2.0
        /// Los puntos de un contorno se equivocan juntos (la máscara, el desenfoque, la sombra): cada foto cuenta como estos
        /// puntos independientes. Contándolos todos, esos errores comunes estiraban la escena entera: el ancho de la pieza
        /// cambiaba un 3 % solo con más vueltas.
        public var independentPoints = 12.0
        /// Ajustar el centro óptico y la focal de cada cámara (iguales en todas sus fotos). El iPhone da como centro óptico
        /// de la frontal el centro justo de la foto, que es un valor de relleno: en la de prueba está a 25 píxeles, y sin
        /// corregirlo la pieza entera se desplazaba milímetros para compensarlo.
        public var fitLens = true
        /// Holgura del centro óptico (parte del lado largo) y de la focal (parte de su valor).
        public var lensCenter = 0.015
        /// Con poca: focal, tamaño de la pieza y distancia se compensan entre sí, y con holgura un error en cualquier sitio
        /// acababa cambiando la escala.
        public var lensFocal = 0.005
        /// La pieza estaba apoyada en la hoja: su punto más bajo toca el plano de los códigos.
        public var restsOnSheet = true
        /// Hasta esta altura sobre la hoja (mm) el contorno casi no cuenta: la sombra y el contacto lo falsean.
        public var shadowBand = 4.0
        public init() {}
    }

    /// Movimiento de una cámara (mm, sistema del STL): x → R·x + t.
    public struct Move: Sendable, Equatable {
        public var rotation = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)
        public var translation = SIMD3<Double>.zero
        public var lens = Lens()
        func apply(_ camera: PartCamera) -> PartCamera {
            var c = lens.apply(camera)
            c.center = rotation.act(camera.center) + translation
            c.rotation = simd_double3x3(rotation) * camera.rotation
            return c
        }
    }

    /// Corrección de la óptica: centro (píxeles) y focal (1 = la que da el iPhone).
    public struct Lens: Codable, Sendable, Equatable {
        public var x = 0.0, y = 0.0, focal = 1.0
        public init() {}
        func apply(_ camera: PartCamera) -> PartCamera {
            var c = camera
            c.cx += x; c.cy += y; c.fx *= focal; c.fy *= focal
            return c
        }
    }

    public struct Stats: Sendable, Equatable {
        /// Mediana de |error| y con qué error se quedan 9 de cada 10 puntos (mm), sin los descartados.
        public var median = 0.0
        public var p90 = 0.0
        /// Mediana con signo: + la pieza se queda corta frente a las fotos, − sobra.
        public var bias = 0.0
        /// Parte de los puntos que no cuadran con nada (máscara mala o algo que al modelo le falta).
        public var discarded = 0.0
        public var points = 0
        public var photos = 0
        /// Esquinas de los códigos de la hoja: error mediano (mm) a la distancia de la pieza.
        public var sheet: Double?
    }

    /// Sitio donde varias fotos coinciden en que a la pieza le falta o le sobra algo.
    public struct Zone: Sendable, Equatable {
        public var id = ""
        public var center: SIMD3<Double>
        public var radius: Double
        /// mm: + falta material (la foto muestra algo que la pieza no tiene), − sobra.
        public var error: Double
        public var photos: [Int]
        public var text: String {
            String(format: "%@ en (%.1f, %.1f, %.1f), radio %.0f mm: ", id, center.x, center.y, center.z, radius)
                + String(format: error > 0 ? "le faltan %.1f mm" : "le sobran %.1f mm", abs(error))
                + " según \(photos.count) fotos (#\(photos.prefix(4).map(String.init).joined(separator: ", #")))"
        }
    }

    public struct Result: Sendable {
        public var values: [Double]
        /// Incertidumbre de cada parámetro (mm o grados).
        public var sigmas: [Double]
        /// Lo que saben las fotos de los parámetros (matriz de información, por filas).
        public var information: [Double]
        public var moves: [Int: Move]
        public var before: Stats
        public var after: Stats
        public var zones: [Zone]
        /// La hoja tras el ajuste: altura bajo la pieza (mm, sistema del STL) e inclinación (grados). La base de una pieza
        /// apoyada en ella está ahí.
        public var sheetHeight: Double?
        public var sheetTilt: Double?
        /// Cuánto se ha movido la hoja desde su sitio de partida (el que daba la escala).
        public var sheetMove: Move?
        /// Error por foto (mediana de |error|, mm), de la peor a la mejor.
        public var worstPhotos: [(index: Int, median: Double, discarded: Double)]
        public var iterations: Int
    }

    /// Esquinas de códigos de la hoja vistas en una foto.
    public struct SheetView: Sendable {
        public var index: Int
        public var corners: [(sheet: SIMD2<Double>, pixel: SIMD2<Double>)]
    }
    /// La hoja y dónde está (sistema del STL): X = R·(x, y, 0) + t.
    public struct Sheet: Sendable {
        public var rotation: simd_quatd
        public var translation: SIMD3<Double>
        public var views: [SheetView]
    }

    struct Ray { var origin: SIMD3<Double>; var direction: SIMD3<Double> }
    static func ray(_ c: PartCamera, _ q: SIMD2<Double>) -> Ray {
        let x = (q.x - c.cx) / c.fx, y = (q.y - c.cy) / c.fy
        let d = c.convention == .openGL ? SIMD3(x, -y, -1) : SIMD3(x, y, 1)
        return Ray(origin: c.center, direction: simd_normalize(c.rotation * d))
    }

    /// Punto del rayo más cercano a la superficie (o más hondo, si la atraviesa).
    @inline(__always) static func closest<F: DistanceField>(_ f: F, _ ray: Ray) -> (value: Double, t: Double) {
        let mid = simd_dot(f.center - ray.origin, ray.direction)
        // Fuera de la esfera de la pieza no hay nada: basta con la cuerda.
        let off = simd_length_squared(ray.origin + ray.direction * mid - f.center), R = f.radius * 1.05 + 1
        let half = off < R * R ? (R * R - off).squareRoot() : 1
        var samples: [(t: Double, v: Double)] = []
        samples.reserveCapacity(48)
        var t = max(1, mid - half), best = (value: Double.greatestFiniteMagnitude, t: mid)
        let end = max(t + 1, mid + half)
        while true {
            let v = f.value(ray.origin + ray.direction * t)
            samples.append((t, v))
            if v < best.value { best = (v, t) }
            if t >= end || samples.count > 400 { break }
            t = min(end, t + max(0.6, abs(v) * 0.9))
        }
        // Entre dos muestras puede haber un punto más cercano: se mira donde cabe.
        var stack: [(Double, Double, Double, Double)] = []
        for i in 1..<max(1, samples.count) { stack.append((samples[i - 1].t, samples[i - 1].v, samples[i].t, samples[i].v)) }
        var budget = 120
        while let (t0, v0, t1, v1) = stack.popLast(), budget > 0 {
            guard t1 - t0 > 0.05, (v0 + v1 - (t1 - t0)) / 2 < best.value - 0.01 else { continue }
            let m = (t0 + t1) / 2, v = f.value(ray.origin + ray.direction * m)
            budget -= 1
            if v < best.value { best = (v, m) }
            stack.append((t0, v0, m, v)); stack.append((m, v, t1, v1))
        }
        return best
    }

    /// Un punto del contorno ya comparado con la superficie.
    struct Sample { var error: Double; var weight: Double; var point: SIMD3<Double> }

    /// Lo que aporta una foto a las ecuaciones.
    struct Block {
        var gg: [Double], gc: [Double], cc = simd6(), bg: [Double], bc = [Double](repeating: 0, count: 6)
        var cost = 0.0
        var samples: [Sample] = []
        var sheetErrors: [Double] = []
    }

    static func tukey(_ r: Double, _ c: Double) -> Double {
        let u = r / c
        guard abs(u) < 1 else { return 0 }
        let k = 1 - u * u
        return k * k
    }
    static func loss(_ r: Double, _ c: Double) -> Double {
        let u = min(1, abs(r / c)), k = 1 - u * u
        return c * c / 6 * (1 - k * k * k)
    }

    /// La hoja casi no puede cambiar de tamaño: es la que da la escala.
    private static let sigmaContour = 0.25, sigmaSheet = 0.35, sheetStretch = 0.002

    /// - Parameters:
    ///   - make: la superficie para unos valores de los parámetros.
    ///   - initial, spreads: valor de partida y holgura de cada parámetro.
    ///   - placement: los que solo colocan la pieza (origen y giros). La incertidumbre de los demás se da con la pieza
    ///     quieta: que toda ella pueda estar 1 mm más allá no hace incierto su largo.
    ///   - moves, sheetMove: cámaras y hoja tal como quedaron en el ajuste anterior.
    public static func solve<S: FitSurface>(contours: [PhotoContour], cameras: [PartCamera], sheet: Sheet? = nil,
                                            initial: [Double] = [], spreads: [Double] = [], limit: @Sendable ([Double]) -> [Double] = { $0 },
                                            placement: Set<Int> = [], moves start: [Int: Move] = [:], sheetMove: Move? = nil, options: Options = Options(),
                                            progress: (@Sendable (Int, [Double], Stats) -> Void)? = nil,
                                            make: @Sendable ([Double]) throws -> S) throws -> Result {
        let byIndex = Dictionary(cameras.map { ($0.shotIndex, $0) }, uniquingKeysWith: { a, _ in a })
        let views = contours.compactMap { c in byIndex[c.index].map { (contour: c, camera: $0) } }
        guard views.count >= 4 else { throw ShapeError("hacen falta al menos 4 fotos alineadas con la pieza recortada (hay \(views.count))") }
        let np = initial.count
        let sheetViews = options.useSheet ? Dictionary((sheet?.views ?? []).map { ($0.index, $0) }, uniquingKeysWith: { a, _ in a }) : [:]
        let useSheet = sheetViews.count >= 3
        // Fotos de la misma cámara (misma focal, más o menos, y mismo tamaño): comparten la corrección de la óptica.
        func family(_ c: PartCamera) -> String { "\(Int(c.width))x\(Int(c.height))·\(Int((log(c.fx / c.width) / 0.12).rounded()))" }
        let families = Array(Set(views.map { family($0.camera) })).sorted(), group = views.map { v in families.firstIndex(of: family(v.camera))! }
        let ng = options.fitLens && options.moveCameras ? families.count : 0
        let ns = useSheet ? 8 : 0, lensAt = np + ns, G = np + ns + 3 * ng
        var lenses = families.indices.map { g in start.isEmpty ? Lens() : views.indices.first { group[$0] == g }.flatMap { start[views[$0].contour.index]?.lens } ?? Lens() }
        let lensSigma = families.indices.map { g -> SIMD3<Double> in
            let c = views[group.firstIndex(of: g)!].camera, side = max(c.width, c.height) * options.lensCenter
            return SIMD3(side, side, options.lensFocal)
        }
        var values = initial
        var surface = try make(values)
        let pivot = surface.field.center
        var moves = views.map { start[$0.contour.index] ?? Move() }
        // Hoja: giro y desplazamiento sobre su sitio de partida, y estirado en horizontal y vertical.
        var sheetPose = (rotation: sheet?.rotation ?? simd_quatd(ix: 0, iy: 0, iz: 0, r: 1), translation: sheet?.translation ?? .zero,
                         stretch: SIMD2<Double>(1, 1))
        let sheetStart = sheetPose
        if let m = sheetMove {
            sheetPose.rotation = simd_normalize(m.rotation * sheetPose.rotation)
            sheetPose.translation = m.rotation.act(sheetPose.translation) + m.translation
        }

        @Sendable func corner(_ s: SIMD2<Double>, _ pose: (rotation: simd_quatd, translation: SIMD3<Double>, stretch: SIMD2<Double>)) -> SIMD3<Double> {
            pose.rotation.act(SIMD3(s.x * pose.stretch.x, s.y * pose.stretch.y, 0)) + pose.translation
        }

        /// Recorre todas las fotos; con `linear`, además las ecuaciones.
        func evaluate(_ surface: S, _ moves: [Move], _ lenses: [Lens], _ sheetPose: (rotation: simd_quatd, translation: SIMD3<Double>, stretch: SIMD2<Double>),
                      tolerance: Double, linear: Bool) -> [Block] {
            let out = UnsafeMutableBufferPointer<Block>.allocate(capacity: views.count)
            _ = out.initialize(from: repeatElement(Block(gg: [], gc: [], bg: []), count: views.count))
            defer { out.deinitialize(); out.deallocate() }
            nonisolated(unsafe) let blocks = out
            let turn = NSLock()
            nonisolated(unsafe) var next = 0
            DispatchQueue.concurrentPerform(iterations: min(views.count, ProcessInfo.processInfo.activeProcessorCount)) { _ in
                let surface = surface.independent(linear: linear)
                while let k = turn.withLock({ () -> Int? in next += 1; return next <= views.count ? next - 1 : nil }) {
                var move = moves[k]
                move.lens = lenses[group[k]]
                let camera = move.apply(views[k].camera), lens = lensAt + 3 * group[k]
                var b = Block(gg: [Double](repeating: 0, count: linear ? G * G : 0), gc: [Double](repeating: 0, count: linear ? G * 6 : 0),
                              bg: [Double](repeating: 0, count: linear ? G : 0))
                var jp = [Double](repeating: 0, count: np), jg = [Double](repeating: 0, count: G), jc = [Double](repeating: 0, count: 6)
                func add(_ r: Double, _ w: Double) {
                    guard linear, w > 0 else { return }
                    for i in 0..<G where jg[i] != 0 {
                        let wi = w * jg[i]
                        for j in 0..<G { b.gg[i * G + j] += wi * jg[j] }
                        for j in 0..<6 { b.gc[i * 6 + j] += wi * jc[j] }
                        b.bg[i] += wi * r
                    }
                    for i in 0..<6 {
                        let wi = w * jc[i]
                        for j in 0..<6 { b.cc[i, j] += wi * jc[j] }
                        b.bc[i] += wi * r
                    }
                }
                b.samples.reserveCapacity(views[k].contour.points.count)
                let share = min(1, options.independentPoints / max(1, views[k].contour.points.reduce(0) { $0 + $1.weight }))
                let up = sheetPose.rotation.act([0, 0, 1])
                for var p in views[k].contour.points {
                    let ray = Self.ray(camera, p.pixel), hit = Self.closest(surface.field, ray)
                    let x = ray.origin + ray.direction * hit.t
                    if useSheet, simd_dot(x - sheetPose.translation, up) * (up.z < 0 ? -1 : 1) < options.shadowBand { p.weight *= 0.08 }
                    b.samples.append(Sample(error: hit.value, weight: p.weight, point: x))
                    let s2 = sigmaContour * sigmaContour
                    b.cost += share * p.weight * loss(hit.value, tolerance) / s2
                    let w = share * p.weight * tukey(hit.value, tolerance) / s2
                    guard linear, w > 0 else { continue }
                    if np > 0 {
                        surface.derivatives(x, value: hit.value, into: &jp)
                        for i in 0..<np { jg[i] = jp[i] }
                    }
                    let g = surface.field.gradient(x), m = simd_cross(x - pivot, g)
                    jc[0] = m.x; jc[1] = m.y; jc[2] = m.z; jc[3] = g.x; jc[4] = g.y; jc[5] = g.z
                    if ng > 0 {
                        // El mismo píxel mira a otro sitio si cambia la óptica.
                        let u = (p.pixel.x - camera.cx) / camera.fx, v = (p.pixel.y - camera.cy) / camera.fy
                        let s = hit.t / (1 + u * u + v * v).squareRoot(), up = camera.convention == .openGL ? -1.0 : 1.0
                        let q = camera.rotation.transpose * g * s
                        jg[lens] = -q.x / camera.fx
                        jg[lens + 1] = -up * q.y / camera.fy
                        jg[lens + 2] = -(q.x * u + up * q.y * v)
                    }
                    add(hit.value, w)
                }
                if useSheet, let view = sheetViews[views[k].contour.index] {
                    for i in 0..<np { jg[i] = 0 }
                    let mmPerPixel = simd_distance(camera.center, pivot) / camera.fx
                    // Cuatro esquinas de un mismo código tampoco son cuatro medidas.
                    let s2 = sigmaSheet * sigmaSheet * max(1, Double(view.corners.count) / 6), tol = max(2.5, tolerance * 0.8)
                    for c in view.corners {
                        let X = corner(c.sheet, sheetPose)
                        guard let q = camera.pixel(X) else { continue }
                        let e = (q - c.pixel) * mmPerPixel, l = simd_length(e)
                        b.sheetErrors.append(l)
                        b.cost += loss(l, tol) / s2
                        let w = tukey(l, tol) / s2
                        guard linear, w > 0 else { continue }
                        // Derivadas numéricas de la proyección respecto al punto.
                        let h = 0.01
                        var J = [SIMD2<Double>](repeating: .zero, count: 3)
                        for a in 0..<3 {
                            var Y = X
                            Y[a] += h
                            guard let qa = camera.pixel(Y) else { continue }
                            J[a] = (qa - q) * mmPerPixel / h
                        }
                        let local = X - sheetPose.translation
                        let ex = sheetPose.rotation.act(SIMD3(c.sheet.x, 0, 0)), ey = sheetPose.rotation.act(SIMD3(0, c.sheet.y, 0))
                        for row in 0..<2 {
                            let g = SIMD3(J[0][row], J[1][row], J[2][row])
                            let turn = simd_cross(local, g), cam = simd_cross(X - pivot, g)
                            for a in 0..<3 { jg[np + a] = turn[a]; jg[np + 3 + a] = g[a]; jc[a] = -cam[a]; jc[3 + a] = -g[a] }
                            jg[np + 6] = simd_dot(g, ex); jg[np + 7] = simd_dot(g, ey)
                            if ng > 0 {
                                jg[lens] = row == 0 ? mmPerPixel : 0
                                jg[lens + 1] = row == 1 ? mmPerPixel : 0
                                jg[lens + 2] = (q - SIMD2(camera.cx, camera.cy))[row] * mmPerPixel
                            }
                            add(e[row], w)
                        }
                    }
                    for i in 0..<ns { jg[np + i] = 0 }
                }
                blocks[k] = b
                }
            }
            return Array(out)
        }

        /// Cuánto se separa de la hoja el punto más bajo de la pieza (mm; negativo si la atraviesa), dónde, y su aportación.
        func contact(_ surface: S, _ sheetPose: (rotation: simd_quatd, translation: SIMD3<Double>, stretch: SIMD2<Double>), linear: Bool) -> Block? {
            guard useSheet, options.restsOnSheet else { return nil }
            let f = surface.field, ex = sheetPose.rotation.act([1, 0, 0]), ey = sheetPose.rotation.act([0, 1, 0]), n = sheetPose.rotation.act([0, 0, 1])
            let middle = f.center - n * simd_dot(f.center - sheetPose.translation, n)
            // Lo más cerca de la pieza que se está en el plano de la hoja: barrido y afinado.
            var best = (value: Double.greatestFiniteMagnitude, u: 0.0, v: 0.0), step = max(2, f.radius / 12)
            for i in -12...12 { for j in -12...12 {
                let u = Double(i) * step, v = Double(j) * step, d = f.value(middle + ex * u + ey * v)
                if d < best.value { best = (d, u, v) }
            } }
            while step > 0.05 {
                step /= 2
                let c = best
                for i in -1...1 { for j in -1...1 {
                    let u = c.u + Double(i) * step, v = c.v + Double(j) * step, d = f.value(middle + ex * u + ey * v)
                    if d < best.value { best = (d, u, v) }
                } }
            }
            var b = Block(gg: [Double](repeating: 0, count: linear ? G * G : 0), gc: [], bg: [Double](repeating: 0, count: linear ? G : 0))
            // Tan firme como una hoja de papel, pero sin arrastrar las cámaras si al modelo le falta de verdad algo por debajo
            // (unas patas): a partir de un cuarto de milímetro tira siempre igual.
            let d = best.value, soft = 0.25, x = middle + ex * best.u + ey * best.v
            let w = 250 * min(1, soft / max(abs(d), 1e-9))
            b.cost = abs(d) <= soft ? 125 * d * d : 250 * soft * (abs(d) - soft / 2)
            guard linear else { return b }
            var J = [Double](repeating: 0, count: G), jp = [Double](repeating: 0, count: np)
            if np > 0 { surface.derivatives(x, value: best.value, into: &jp); for i in 0..<np { J[i] = jp[i] } }
            let g = f.gradient(x), turn = simd_cross(x - sheetPose.translation, g)
            for a in 0..<3 { J[np + a] = turn[a]; J[np + 3 + a] = g[a] }
            for i in 0..<G where J[i] != 0 { b.bg[i] = w * J[i] * best.value; for j in 0..<G { b.gg[i * G + j] = w * J[i] * J[j] } }
            return b
        }

        /// Alejarse del punto de partida también cuesta.
        func priorCost(_ values: [Double], _ moves: [Move], _ lenses: [Lens], _ s: (rotation: simd_quatd, translation: SIMD3<Double>, stretch: SIMD2<Double>)) -> Double {
            var c = 0.0
            for i in 0..<np { c += pow((values[i] - initial[i]) / spreads[i], 2) / 2 }
            if options.moveCameras {
                for m in moves {
                    let (w, t) = shift(m, pivot)
                    c += simd_length_squared(w) / pow(options.cameraTurn, 2) / 2 + simd_length_squared(t) / pow(options.cameraShift, 2) / 2
                }
            }
            for g in 0..<ng {
                c += pow(lenses[g].x / lensSigma[g].x, 2) / 2 + pow(lenses[g].y / lensSigma[g].y, 2) / 2 + pow((lenses[g].focal - 1) / lensSigma[g].z, 2) / 2
            }
            if useSheet {
                c += simd_length_squared(s.translation - sheetStart.translation) / 50 + simd_length_squared(s.stretch - 1) / (2 * sheetStretch * sheetStretch)
            }
            return c
        }

        func stats(_ blocks: [Block], tolerance: Double) -> Stats {
            var used: [Double] = [], total = 0.0, lost = 0.0
            for b in blocks { for s in b.samples {
                total += s.weight
                if abs(s.error) < tolerance { used.append(s.error) } else { lost += s.weight }
            } }
            let sorted = used.map(abs).sorted(), signed = used.sorted(), sh = blocks.flatMap(\.sheetErrors).sorted()
            return Stats(median: sorted.isEmpty ? 0 : sorted[sorted.count / 2], p90: sorted.isEmpty ? 0 : sorted[sorted.count * 9 / 10],
                         bias: signed.isEmpty ? 0 : signed[signed.count / 2], discarded: total > 0 ? lost / total : 0,
                         points: used.count, photos: blocks.count, sheet: sh.isEmpty ? nil : sh[sh.count / 2])
        }

        let report = 2.5 // mm: más desviado que esto no es imprecisión, es otra cosa
        var blocks = evaluate(surface, moves, lenses, sheetPose, tolerance: report, linear: false)
        let before = stats(blocks, tolerance: report)
        var tolerance = options.startTolerance
        // Si ya encaja bien, no hace falta empezar tan abierto.
        if before.p90 < 1.5, before.discarded < 0.15 { tolerance = max(options.endTolerance, 2.5) }
        /// Lo que se minimiza al final, para saber si un estado es mejor que otro.
        func objective() -> Double {
            evaluate(surface, moves, lenses, sheetPose, tolerance: options.endTolerance, linear: false).reduce(0) { $0 + $1.cost }
                + (contact(surface, sheetPose, linear: false)?.cost ?? 0) + priorCost(values, moves, lenses, sheetPose)
        }
        let first = (values, surface, moves, lenses, sheetPose, cost: objective())
        // Casi sin amortiguar desde el principio: amortiguar reparte mal lo que se mueve la pieza entre su origen y sus medidas.
        var damping = 1e-7, iterations = 0
        var covariance = [Double](repeating: 0, count: np)

        for iteration in 0..<options.iterations where G > 0 || options.moveCameras {
            iterations = iteration + 1
            blocks = evaluate(surface, moves, lenses, sheetPose, tolerance: tolerance, linear: true)
            let touch = contact(surface, sheetPose, linear: true)
            let cost = blocks.reduce(0) { $0 + $1.cost } + (touch?.cost ?? 0) + priorCost(values, moves, lenses, sheetPose)
            var improved = false, moving = false
            for _ in 0..<5 {
                // Cada cámara se despeja por separado (complemento de Schur): el sistema grande solo tiene los parámetros.
                var A = [Double](repeating: 0, count: G * G), rhs = [Double](repeating: 0, count: G)
                if let touch {
                    for i in 0..<(G * G) { A[i] += touch.gg[i] }
                    for i in 0..<G { rhs[i] -= touch.bg[i] }
                }
                var inverses: [simd6?] = []
                for (k, b) in blocks.enumerated() {
                    for i in 0..<(G * G) { A[i] += b.gg[i] }
                    for i in 0..<G { rhs[i] -= b.bg[i] }
                    guard options.moveCameras else { inverses.append(nil); continue }
                    var cc = b.cc
                    let (w, t) = shift(moves[k], pivot)
                    var bc = b.bc
                    for i in 0..<3 {
                        cc[i, i] += 1 / pow(options.cameraTurn, 2); cc[i + 3, i + 3] += 1 / pow(options.cameraShift, 2)
                        bc[i] += w[i] / pow(options.cameraTurn, 2); bc[i + 3] += t[i] / pow(options.cameraShift, 2)
                    }
                    for i in 0..<6 { cc[i, i] *= 1 + damping }
                    guard let inv = cc.inverted() else { inverses.append(nil); continue }
                    inverses.append(inv)
                    blocks[k].bc = b.bc // sin tocar: el prior se suma en cada intento
                    guard G > 0 else { continue }
                    var gi = [Double](repeating: 0, count: G * 6)
                    for i in 0..<G { for j in 0..<6 { var s = 0.0; for l in 0..<6 { s += b.gc[i * 6 + l] * inv[l, j] }; gi[i * 6 + j] = s } }
                    for i in 0..<G {
                        for j in 0..<G { var s = 0.0; for l in 0..<6 { s += gi[i * 6 + l] * b.gc[j * 6 + l] }; A[i * G + j] -= s }
                        for l in 0..<6 { rhs[i] += gi[i * 6 + l] * bc[l] }
                    }
                }
                for i in 0..<np {
                    A[i * G + i] += 1 / (spreads[i] * spreads[i])
                    rhs[i] -= (values[i] - initial[i]) / (spreads[i] * spreads[i])
                }
                if useSheet {
                    let d = sheetPose.translation - sheetStart.translation
                    for a in 0..<3 {
                        A[(np + a) * G + np + a] += 1 / (0.05 * 0.05)
                        A[(np + 3 + a) * G + np + 3 + a] += 1 / 25
                        rhs[np + 3 + a] -= d[a] / 25
                    }
                    for a in 0..<2 {
                        A[(np + 6 + a) * G + np + 6 + a] += 1 / (sheetStretch * sheetStretch)
                        rhs[np + 6 + a] -= (sheetPose.stretch[a] - 1) / (sheetStretch * sheetStretch)
                    }
                }
                for g in 0..<ng {
                    let at = lensAt + 3 * g, now = SIMD3(lenses[g].x, lenses[g].y, lenses[g].focal - 1)
                    for a in 0..<3 {
                        let w = 1 / (lensSigma[g][a] * lensSigma[g][a])
                        A[(at + a) * G + at + a] += w
                        rhs[at + a] -= now[a] * w
                    }
                }
                if np > 0 {
                    var still = A
                    for i in placement where i < np { still[i * G + i] += 1e9 }
                    covariance = Cholesky.inverseDiagonal(still, G).map { Array($0.prefix(np)) } ?? covariance
                }
                for i in 0..<G { A[i * G + i] *= 1 + damping }
                guard let dg = G == 0 ? [] : Cholesky.solve(A, rhs, G) else { damping *= 10; continue }

                var nextMoves = moves
                if options.moveCameras {
                    for (k, b) in blocks.enumerated() {
                        guard let inv = inverses[k] else { continue }
                        let (w, t) = shift(moves[k], pivot)
                        var r = [Double](repeating: 0, count: 6)
                        for i in 0..<6 {
                            r[i] = -b.bc[i] - (i < 3 ? w[i] / pow(options.cameraTurn, 2) : t[i - 3] / pow(options.cameraShift, 2))
                            for j in 0..<G { r[i] -= b.gc[j * 6 + i] * dg[j] }
                        }
                        var d = [Double](repeating: 0, count: 6)
                        for i in 0..<6 { for j in 0..<6 { d[i] += inv[i, j] * r[j] } }
                        nextMoves[k] = moved(moves[k], by: SIMD3(d[0], d[1], d[2]), SIMD3(d[3], d[4], d[5]), pivot)
                    }
                }
                var next = values
                for i in 0..<np { next[i] += max(-2 * spreads[i], min(2 * spreads[i], dg[i])) }
                next = limit(next)
                var nextSheet = sheetPose
                if useSheet {
                    let w = SIMD3(dg[np], dg[np + 1], dg[np + 2]), a = simd_length(w)
                    if a > 1e-12 { nextSheet.rotation = simd_normalize(simd_quatd(angle: a, axis: w / a) * sheetPose.rotation) }
                    nextSheet.translation += SIMD3(dg[np + 3], dg[np + 4], dg[np + 5])
                    nextSheet.stretch += SIMD2(dg[np + 6], dg[np + 7])
                }
                var nextLenses = lenses
                for g in 0..<ng {
                    let at = lensAt + 3 * g
                    nextLenses[g].x += dg[at]; nextLenses[g].y += dg[at + 1]
                    // Relativa a la focal ya corregida.
                    nextLenses[g].focal *= 1 + max(-0.03, min(0.03, dg[at + 2]))
                }
                guard let candidate = np > 0 ? try? make(next) : surface else { damping *= 10; continue }
                let trial = evaluate(candidate, nextMoves, nextLenses, nextSheet, tolerance: tolerance, linear: false)
                let newCost = trial.reduce(0) { $0 + $1.cost } + (contact(candidate, nextSheet, linear: false)?.cost ?? 0) + priorCost(next, nextMoves, nextLenses, nextSheet)
                if newCost < cost {
                    improved = newCost < cost * (1 - 2e-4)
                    moving = (0..<np).contains { abs(next[$0] - values[$0]) > 0.02 * spreads[$0] }
                    values = next; moves = nextMoves; lenses = nextLenses; sheetPose = nextSheet; surface = candidate
                    damping = max(1e-8, damping / 20)
                    blocks = trial
                    break
                }
                damping *= 30
            }
            progress?(iterations, values, stats(blocks, tolerance: report))
            if tolerance > options.endTolerance {
                tolerance = max(options.endTolerance, tolerance * 0.6)
            } else if !improved && !moving {
                break
            }
        }

        // Con pocas fotos, abrir la tolerancia puede llevar a un sitio peor que el de partida: entonces no se cambia nada.
        if objective() > first.cost { (values, surface, moves, lenses, sheetPose) = (first.0, first.1, first.2, first.3, first.4) }
        blocks = evaluate(surface, moves, lenses, sheetPose, tolerance: report, linear: np > 0)
        let after = stats(blocks, tolerance: report)
        var information = [Double](repeating: 0, count: np * np)
        for b in blocks { for i in 0..<np { for j in 0..<np { information[i * np + j] += b.gg[i * G + j] } } }
        let inflation = max(0.5, after.median / 0.67 / sigmaContour)
        var worst: [(index: Int, median: Double, discarded: Double)] = []
        for (k, b) in blocks.enumerated() where !b.samples.isEmpty {
            let e = b.samples.map { abs($0.error) }.sorted()
            worst.append((views[k].contour.index, e[e.count / 2], Double(e.filter { $0 > report }.count) / Double(e.count)))
        }
        worst.sort { $0.median > $1.median }
        // Una foto con media silueta fuera de sitio tiene mala la máscara: no opina sobre qué le falta a la pieza.
        let suspicious = Set(worst.filter { $0.discarded > 0.35 }.map(\.index))
        var height: Double?, tilt: Double?
        if useSheet {
            let n = sheetPose.rotation.act([0, 0, 1])
            height = sheetPose.translation.z - ((pivot.x - sheetPose.translation.x) * n.x + (pivot.y - sheetPose.translation.y) * n.y) / (abs(n.z) > 0.1 ? n.z : 1)
            tilt = acos(min(1, abs(n.z))) * 180 / .pi
        }
        let back = simd_normalize(sheetPose.rotation * sheetStart.rotation.inverse)
        let drift = Move(rotation: back, translation: sheetPose.translation - back.act(sheetStart.translation))
        for k in moves.indices { moves[k].lens = lenses[group[k]] }
        return Result(values: values, sigmas: covariance.map { max(0, $0).squareRoot() * inflation }, information: information,
                      moves: Dictionary(uniqueKeysWithValues: zip(views.map(\.contour.index), moves)), before: before, after: after,
                      zones: zones(blocks.enumerated().filter { !suspicious.contains(views[$0.offset].contour.index) }
                          .flatMap { k, b in b.samples.map { (views[k].contour.index, $0) } }, typical: after.median),
                      sheetHeight: height, sheetTilt: tilt, sheetMove: useSheet ? drift : nil, worstPhotos: worst, iterations: iterations)
    }

    /// Giro (vector) y desplazamiento del pivote de un movimiento.
    static func shift(_ m: Move, _ pivot: SIMD3<Double>) -> (SIMD3<Double>, SIMD3<Double>) {
        let q = m.rotation.real < 0 ? simd_quatd(vector: -m.rotation.vector) : m.rotation
        let s = simd_length(q.imag), a = 2 * atan2(s, q.real)
        return (s > 1e-12 ? q.imag / s * a : 2 * q.imag, m.rotation.act(pivot) + m.translation - pivot)
    }

    static func moved(_ m: Move, by w: SIMD3<Double>, _ t: SIMD3<Double>, _ pivot: SIMD3<Double>) -> Move {
        let a = simd_length(w)
        let dq = a > 1e-14 ? simd_quatd(angle: a, axis: w / a) : simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)
        // x → dq·(R·x + T − p) + p + t
        return Move(rotation: simd_normalize(dq * m.rotation), translation: dq.act(m.translation - pivot) + pivot + t, lens: m.lens)
    }

    /// Agrupa los puntos que no encajan: solo cuenta lo que varias fotos ven en el mismo sitio.
    static func zones(_ samples: [(photo: Int, sample: Sample)], typical: Double) -> [Zone] {
        struct Key: Hashable { var x: Int, y: Int, z: Int, sign: Bool }
        let cell = 4.0, threshold = max(0.6, 3 * typical)
        var cells: [Key: [Int]] = [:]
        for (i, s) in samples.enumerated() where abs(s.sample.error) > threshold && abs(s.sample.error) < 25 && s.sample.weight > 0.5 {
            let p = s.sample.point / cell
            cells[Key(x: Int(p.x.rounded(.down)), y: Int(p.y.rounded(.down)), z: Int(p.z.rounded(.down)), sign: s.sample.error > 0), default: []].append(i)
        }
        var visited: Set<Key> = [], out: [Zone] = []
        for start in cells.keys.sorted(by: { (cells[$0]!.count, $0.x, $0.y, $0.z) > (cells[$1]!.count, $1.x, $1.y, $1.z) }) where !visited.contains(start) {
            var members: [Int] = [], stack = [start]
            visited.insert(start)
            while let k = stack.popLast() {
                members += cells[k]!
                for dx in -1...1 { for dy in -1...1 { for dz in -1...1 {
                    let n = Key(x: k.x + dx, y: k.y + dy, z: k.z + dz, sign: k.sign)
                    if let c = cells[n], c.count >= 2, visited.insert(n).inserted { stack.append(n) }
                } } }
            }
            let photos = Dictionary(grouping: members, by: { samples[$0].photo })
            guard photos.count >= 4 else { continue }
            let c = members.map { samples[$0].sample.point }.reduce(.zero, +) / Double(members.count)
            let far = members.map { simd_distance(samples[$0].sample.point, c) }.sorted()
            // Lo que ve cada foto en su peor punto, y de ahí la mediana.
            let peaks = photos.values.map { $0.map { samples[$0].sample.error }.max { abs($0) < abs($1) }! }.sorted()
            out.append(Zone(center: c, radius: far[far.count * 9 / 10], error: peaks[peaks.count / 2],
                            photos: photos.sorted { ($0.value.count, $1.key) > ($1.value.count, $0.key) }.map(\.key)))
        }
        out.sort { abs($0.error) * Double($0.photos.count) > abs($1.error) * Double($1.photos.count) }
        return out.prefix(12).enumerated().map { i, z in var z = z; z.id = "M\(i + 1)"; return z }
    }
}

/// Matriz 6 × 6 de una cámara.
struct simd6: Sendable {
    private var m = [Double](repeating: 0, count: 36)
    subscript(_ i: Int, _ j: Int) -> Double { get { m[i * 6 + j] } set { m[i * 6 + j] = newValue } }
    func inverted() -> simd6? {
        guard let inv = Cholesky.inverse(m, 6) else { return nil }
        var out = simd6()
        out.m = inv
        return out
    }
}

enum Cholesky {
    static func factor(_ a: [Double], _ n: Int) -> [Double]? {
        var l = a
        for j in 0..<n {
            var d = l[j * n + j]
            for k in 0..<j { d -= l[j * n + k] * l[j * n + k] }
            guard d > 1e-14, d.isFinite else { return nil }
            let s = d.squareRoot()
            l[j * n + j] = s
            for i in (j + 1)..<max(n, j + 1) {
                var v = l[i * n + j]
                for k in 0..<j { v -= l[i * n + k] * l[j * n + k] }
                l[i * n + j] = v / s
            }
        }
        return l
    }
    static func substitute(_ l: [Double], _ b: [Double], _ n: Int) -> [Double] {
        var x = b
        for i in 0..<n { for k in 0..<i { x[i] -= l[i * n + k] * x[k] }; x[i] /= l[i * n + i] }
        for i in stride(from: n - 1, through: 0, by: -1) { for k in (i + 1)..<max(n, i + 1) { x[i] -= l[k * n + i] * x[k] }; x[i] /= l[i * n + i] }
        return x
    }
    static func solve(_ a: [Double], _ b: [Double], _ n: Int) -> [Double]? { factor(a, n).map { substitute($0, b, n) } }
    static func inverse(_ a: [Double], _ n: Int) -> [Double]? {
        guard let l = factor(a, n) else { return nil }
        var out = [Double](repeating: 0, count: n * n)
        for j in 0..<n {
            var e = [Double](repeating: 0, count: n)
            e[j] = 1
            let x = substitute(l, e, n)
            for i in 0..<n { out[i * n + j] = x[i] }
        }
        return out
    }
    static func inverseDiagonal(_ a: [Double], _ n: Int) -> [Double]? { inverse(a, n).map { m in (0..<n).map { m[$0 * n + $0] } } }
}
