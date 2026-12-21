import CoreGraphics
import CoreText
import Foundation
import simd

/// Distancia con signo a una superficie (mm; negativa dentro).
public protocol DistanceField: Sendable {
    func value(_ p: SIMD3<Double>) -> Double
    /// Esfera que contiene la pieza.
    var center: SIMD3<Double> { get }
    var radius: Double { get }
    /// Una copia que no comparte nada con esta: varios hilos leyendo la misma se estorban (cuentan referencias en la misma
    /// línea de memoria) y van más lentos que uno solo.
    func independent() -> Self
}

extension DistanceField {
    public func independent() -> Self { self }

    /// Reparte `count` trabajos entre los núcleos, cada hilo con su propia copia de la superficie.
    public func parallel(_ count: Int, batch: Int = 1, _ body: @Sendable (Self, Int) -> Void) {
        let workers = min(count, ProcessInfo.processInfo.activeProcessorCount)
        guard workers > 1 else { for i in 0..<count { body(self, i) }; return }
        let turn = NSLock()
        nonisolated(unsafe) var next = 0
        DispatchQueue.concurrentPerform(iterations: workers) { _ in
            let mine = independent()
            while true {
                turn.lock()
                let from = next
                next += batch
                turn.unlock()
                guard from < count else { return }
                for i in from..<min(from + batch, count) { body(mine, i) }
            }
        }
    }

    public func gradient(_ p: SIMD3<Double>, step e: Double = 0.01) -> SIMD3<Double> {
        SIMD3(value(p + SIMD3(e, 0, 0)) - value(p - SIMD3(e, 0, 0)),
              value(p + SIMD3(0, e, 0)) - value(p - SIMD3(0, e, 0)),
              value(p + SIMD3(0, 0, e)) - value(p - SIMD3(0, 0, e))) / (2 * e)
    }
}

/// Dónde está un sistema propio dentro del STL: STL = scale · R · p + origin.
public struct ShapePlacement: Sendable {
    public var rotation: simd_double3x3
    public var origin: SIMD3<Double>
    public var scale: Double

    public init(_ frame: ShapeModel.Frame? = nil, values: [String: Double] = [:], base: ShapeModel.Base? = nil) throws {
        let (r, o) = try ShapeSolid.placement(frame, values)
        if let base {
            let b = simd_double3x3(base.quaternion)
            (rotation, origin, scale) = (b * r, base.scale * (b * o) + base.shift, base.scale)
        } else {
            (rotation, origin, scale) = (r, o, 1)
        }
    }

    /// Un sistema girado dentro de este (para mirar de frente un chaflán o una cara inclinada).
    public func inside(_ frame: ShapeModel.Frame, values: [String: Double] = [:]) throws -> ShapePlacement {
        var p = self
        let inner = try ShapePlacement(frame, values: values)
        p.rotation = rotation * inner.rotation
        p.origin = world(inner.origin)
        return p
    }

    public func world(_ p: SIMD3<Double>) -> SIMD3<Double> { rotation * p * scale + origin }
    public func local(_ p: SIMD3<Double>) -> SIMD3<Double> { rotation.transpose * (p - origin) / scale }
}

/// Un `ShapeModel` con sus números ya resueltos, listo para evaluar.
public struct ShapeSolid: DistanceField {
    typealias Field = @Sendable (SIMD3<Double>) -> Double

    struct Piece: Sendable {
        var operation: ShapeModel.Operation
        /// Recibe también la distancia a lo que ya hay (para grabar sobre la superficie).
        var field: @Sendable (SIMD3<Double>, Double) -> Double
        var center: SIMD3<Double>
        var radius: Double
        var blend: Double
        var chamfer: Bool
    }

    let pieces: [Piece]
    private let model: ShapeModel
    private let values: [String: Double]
    let toLocal: simd_double3x3
    let origin: SIMD3<Double>
    let scale: Double
    public let center: SIMD3<Double>
    public let radius: Double

    public init(_ model: ShapeModel, parameters: [String: Double]? = nil) throws {
        let values = parameters ?? model.values
        guard !model.parts.isEmpty else { throw ShapeError("el modelo no tiene partes") }
        self.model = model
        self.values = values
        let place = try ShapePlacement(model.frame, values: values, base: model.base)
        scale = place.scale
        toLocal = place.rotation.transpose * (1 / place.scale)
        origin = place.origin
        pieces = try Self.compile(model.parts, values, path: "parts")
        guard pieces.first?.operation == .add else { throw ShapeError("la primera parte tiene que ser add: no hay nada que cortar") }
        let (c, r) = Self.bound(pieces)
        guard r.isFinite, r > 0, r < 5000 else { throw ShapeError("el modelo no tiene un tamaño válido") }
        center = place.world(c)
        radius = r * place.scale
    }

    public func independent() -> ShapeSolid { (try? ShapeSolid(model, parameters: values)) ?? self }

    public func value(_ p: SIMD3<Double>) -> Double { Self.evaluate(pieces, toLocal * (p - origin)) * scale }

    /// Del STL al sistema propio del modelo y al revés.
    public func local(_ p: SIMD3<Double>) -> SIMD3<Double> { toLocal * (p - origin) }
    public func world(_ p: SIMD3<Double>) -> SIMD3<Double> { toLocal.transpose * p * scale * scale + origin }

    /// Parte (de las que suman) cuya superficie pasa más cerca de un punto del STL: para decir de qué se habla.
    public func partName(near p: SIMD3<Double>) -> String? {
        let q = toLocal * (p - origin)
        let near = pieces.indices.filter { pieces[$0].operation == .add && pieces[$0].radius.isFinite }
            .min { abs(pieces[$0].field(q, 0)) < abs(pieces[$1].field(q, 0)) }
        return near.map { model.parts[$0].id ?? "\(model.parts[$0].shape.rawValue) \($0 + 1)" }
    }

    // MARK: - Evaluar

    @inline(__always) static func evaluate(_ pieces: [Piece], _ q: SIMD3<Double>) -> Double {
        var d = Double.greatestFiniteMagnitude
        for piece in pieces {
            // Lejos de esta parte no puede cambiar nada: se salta sin calcularla.
            let away = piece.radius.isFinite ? simd_distance(q, piece.center) - piece.radius : -1
            switch piece.operation {
            case .add:
                if away > max(d, piece.blend) { continue }
                d = join(d, piece.field(q, d), piece.blend, piece.chamfer)
            case .cut:
                if away > piece.blend, -away <= d { continue }
                d = -join(-d, piece.field(q, d), piece.blend, piece.chamfer)
            case .intersect:
                d = -join(-d, -piece.field(q, d), piece.blend, piece.chamfer)
            }
        }
        return d
    }

    /// Unión con empalme de radio `r` (cóncavo) o chaflán.
    @inline(__always) static func join(_ a: Double, _ b: Double, _ r: Double, _ chamfer: Bool) -> Double {
        let m = min(a, b)
        guard r > 0 else { return m }
        if chamfer { return min(m, (a - r + b) * 0.5.squareRoot()) }
        guard a < r, b < r else { return m }
        let u = max(r - a, 0), v = max(r - b, 0)
        return max(r, m) - (u * u + v * v).squareRoot()
    }

    static func bound(_ pieces: [Piece]) -> (SIMD3<Double>, Double) {
        var lo = SIMD3<Double>(repeating: .infinity), hi = -lo
        for p in pieces where p.operation == .add && p.radius.isFinite {
            lo = simd_min(lo, p.center - p.radius)
            hi = simd_max(hi, p.center + p.radius)
        }
        let c = (lo + hi) / 2
        var r = 0.0
        for p in pieces where p.operation == .add && p.radius.isFinite { r = max(r, simd_distance(c, p.center) + p.radius) }
        return (c, r)
    }

    // MARK: - Compilar

    static func vector(_ v: [ShapeNumber]?, _ n: Int, _ values: [String: Double], _ what: String) throws -> [Double] {
        guard let v, v.count == n else { throw ShapeError("\(what): hacen falta \(n) números") }
        return try v.map { try $0.resolve(values) }
    }
    static func vector3(_ v: [ShapeNumber]?, _ values: [String: Double], _ what: String) throws -> SIMD3<Double> {
        let a = try vector(v, 3, values, what)
        return SIMD3(a[0], a[1], a[2])
    }
    static func points(_ v: [[ShapeNumber]], _ values: [String: Double], _ what: String) throws -> [SIMD2<Double>] {
        try v.enumerated().map { i, p in
            let a = try vector(p, 2, values, "\(what)[\(i)]")
            return SIMD2(a[0], a[1])
        }
    }

    static func placement(_ f: ShapeModel.Frame?, _ values: [String: Double]) throws -> (simd_double3x3, SIMD3<Double>) {
        guard let f else { return (matrix_identity_double3x3, .zero) }
        let d = Double.pi / 180
        let yaw = try f.yaw?.resolve(values) ?? 0, pitch = try f.pitch?.resolve(values) ?? 0, roll = try f.roll?.resolve(values) ?? 0
        let q = simd_quatd(angle: yaw * d, axis: [0, 0, 1]) * simd_quatd(angle: pitch * d, axis: [0, 1, 0]) * simd_quatd(angle: roll * d, axis: [1, 0, 0])
        return (simd_double3x3(q), try f.origin.map { try vector3($0, values, "frame.origin") } ?? .zero)
    }

    static func compile(_ nodes: [ShapeModel.Node], _ values: [String: Double], path: String) throws -> [Piece] {
        try nodes.enumerated().map { i, node in
            do {
                return try compile(node, values, path: "\(path)[\(i)]")
            } catch let e as ShapeError {
                guard !e.message.hasPrefix("parts[") else { throw e }
                throw ShapeError("\(path)[\(i)]\(node.id.map { " «\($0)»" } ?? "") (\(node.shape.rawValue)): \(e.message)")
            }
        }
    }

    static func compile(_ node: ShapeModel.Node, _ values: [String: Double], path: String) throws -> Piece {
        func number(_ n: ShapeNumber?, _ fallback: Double) throws -> Double { try n?.resolve(values) ?? fallback }
        let round = try number(node.round, 0)
        guard round >= 0 else { throw ShapeError("round no puede ser negativo") }
        var field: Field
        var center = SIMD3<Double>.zero, radius = Double.infinity
        var surface: (@Sendable (SIMD3<Double>, Double) -> Double)?

        switch node.shape {
        case .box:
            center = try vector3(node.center, values, "center")
            let size = try vector3(node.size, values, "size")
            guard size.min() > 0 else { throw ShapeError("size tiene que ser positivo") }
            let r = min(round, size.min() / 2 - 1e-6), half = size / 2 - r, c = center
            field = { p in
                let q = abs(p - c) - half
                return simd_length(simd_max(q, .zero)) + min(max(q.x, max(q.y, q.z)), 0) - r
            }
            radius = simd_length(size) / 2

        case .sphere:
            center = try vector3(node.center, values, "center")
            let r = try number(node.r, 0), c = center
            guard r > 0 else { throw ShapeError("r tiene que ser positivo") }
            field = { simd_distance($0, c) - r }
            radius = r

        case .cylinder:
            let a = try vector3(node.from, values, "from"), b = try vector3(node.to, values, "to")
            let ra = try number(node.r, 0), rb = try number(node.r2, ra)
            guard simd_distance(a, b) > 1e-6 else { throw ShapeError("from y to coinciden") }
            guard ra >= 0, rb >= 0, max(ra, rb) > 0 else { throw ShapeError("r tiene que ser positivo") }
            let axis = simd_normalize(b - a), r = min(round, simd_distance(a, b) / 2 - 1e-6, max(1e-6, min(ra, rb) > 0 ? min(ra, rb) : 0))
            field = cone(a + axis * r, b - axis * r, max(ra - r, 0), max(rb - r, 0), r)
            center = (a + b) / 2
            radius = (pow(simd_distance(a, b) / 2, 2) + pow(max(ra, rb), 2)).squareRoot()

        case .prism:
            guard let plane = node.plane else { throw ShapeError("falta plane (xy, xz o yz)") }
            guard let profile = node.profile else { throw ShapeError("falta profile") }
            let range = try vector(node.range, 2, values, "range")
            let n0 = min(range[0], range[1]), n1 = max(range[0], range[1])
            guard n1 - n0 > 1e-6 else { throw ShapeError("range está vacío") }
            let flat = try ShapeProfile(profile, values)
            // El extremo «final» del taper es el segundo valor de range.
            let end = range[1], start = range[0]
            let scale = try node.taper?.scale.map { try vector($0, 2, values, "taper.scale") } ?? [1, 1]
            let shift = try node.taper?.shift.map { try vector($0, 2, values, "taper.shift") } ?? [0, 0]
            let pivot = try node.taper?.center.map { try vector($0, 2, values, "taper.center") } ?? [0, 0]
            guard scale.min()! > 0.01 else { throw ShapeError("taper.scale tiene que ser mayor que 0,01") }
            let tapered = node.taper != nil
            let r = min(round, (n1 - n0) / 2 - 1e-6), mid = (n0 + n1) / 2, half = (n1 - n0) / 2
            field = { p in
                let (uv, n) = plane.split(p)
                var d2: Double
                if tapered {
                    let t = (n - start) / (end - start)
                    let s = SIMD2(max(0.01, 1 + (scale[0] - 1) * t), max(0.01, 1 + (scale[1] - 1) * t))
                    let c = SIMD2(pivot[0], pivot[1])
                    d2 = flat.distance((uv - SIMD2(shift[0], shift[1]) * t - c) / s + c) * min(s.x, s.y)
                } else {
                    d2 = flat.distance(uv)
                }
                d2 += r
                let dn = abs(n - mid) - half + r
                let u = max(d2, 0), v = max(dn, 0)
                return min(max(d2, dn), 0) + (u * u + v * v).squareRoot() - r
            }
            center = plane.join(flat.center, mid)
            let grow = max(1, scale.max()!)
            radius = (pow(flat.radius * grow + hypot(shift[0], shift[1])
                          + (tapered ? simd_distance(flat.center, SIMD2(pivot[0], pivot[1])) * (grow - min(1, scale.min()!)) : 0), 2) + half * half).squareRoot()

        case .revolve:
            let c = try node.center.map { try vector3($0, values, "center") } ?? .zero
            let axis = node.axis ?? "z"
            guard let k = ["x", "y", "z"].firstIndex(of: axis) else { throw ShapeError("axis: x, y o z") }
            let outline = try points(node.outline ?? [], values, "outline")
            guard outline.count >= 3 else { throw ShapeError("outline necesita al menos 3 puntos [radio, altura]") }
            guard outline.allSatisfy({ $0.x >= -1e-9 }) else { throw ShapeError("outline: el radio no puede ser negativo") }
            let flat = Polygon(outline, round: round, skipAxis: true)
            field = { p in
                let q = p - c
                let h = q[k]
                let r = (max(0, simd_length_squared(q) - h * h)).squareRoot()
                return flat.distance(SIMD2(r, h))
            }
            let h0 = outline.map(\.y).min()!, h1 = outline.map(\.y).max()!
            center = c
            center[k] += (h0 + h1) / 2
            radius = (pow((h1 - h0) / 2, 2) + pow(outline.map(\.x).max()!, 2)).squareRoot()

        case .hull:
            guard let loops = node.loops, loops.count >= 2 else { throw ShapeError("loops necesita al menos 2 secciones") }
            var cloud: [SIMD3<Double>] = []
            for loop in loops {
                let at = try loop.at.resolve(values)
                cloud += try ShapeProfile.boundary(loop.profile, values).map { loop.plane.join($0, at) }
            }
            guard round == 0 else { throw ShapeError("hull no admite round: redondea con blend o usa prism") }
            let planes = try ConvexHull.planes(cloud)
            // Exacta por dentro; por fuera, junto a las aristas, se queda algo corta (la superficie es la misma).
            field = { p in
                var d = -Double.greatestFiniteMagnitude
                for h in planes { d = max(d, simd_dot(h.normal, p) - h.offset) }
                return d
            }
            center = cloud.reduce(.zero, +) / Double(cloud.count)
            radius = cloud.map { simd_distance($0, center) }.max()!

        case .engrave, .emboss:
            guard let plane = node.plane else { throw ShapeError("falta plane (xy, xz o yz)") }
            guard let profile = node.profile else { throw ShapeError("falta profile") }
            let flat = try ShapeProfile(profile, values)
            let depth = try number(node.depth, 0)
            guard depth > 0 else { throw ShapeError("depth tiene que ser positivo") }
            let range = try node.range.map { try vector($0, 2, values, "range") }
            let n0 = range.map { min($0[0], $0[1]) } ?? -.infinity, n1 = range.map { max($0[0], $0[1]) } ?? .infinity
            let raised = node.shape == .emboss
            surface = { p, body in
                let (uv, n) = plane.split(p)
                let side = max(n0 - n, n - n1)
                // Lejos del grabado basta con una cota: calcular la línea entera en cada punto era lo más lento.
                let near = simd_distance(uv, flat.center) - flat.radius
                let shell = raised ? body - depth : -(body + depth)
                if near > 2 || side > 2 { return max(near, side, shell) }
                return max(flat.distance(uv), side, shell)
            }
            field = { _ in 0 }

        case .group:
            guard let inner = node.parts, !inner.isEmpty else { throw ShapeError("un group necesita parts") }
            let pieces = try compile(inner, values, path: "parts")
            guard pieces[0].operation == .add else { throw ShapeError("la primera parte de un group tiene que ser add") }
            field = { evaluate(pieces, $0) }
            (center, radius) = bound(pieces)
        }

        // Copias y espejos en el sistema de la forma; el giro propio, por fuera.
        if let surface {
            var layered = surface
            if let rep = node.repeat {
                // Copias del dibujo en su plano; la superficie sobre la que se graba es siempre la misma.
                let flat = try ShapeProfile(node.profile!, values), (nearest, _) = try copies(rep, values, around: node.plane!.join(flat.center, 0))
                layered = { p, body in
                    var d = Double.greatestFiniteMagnitude
                    nearest(p) { d = min(d, surface($0, body)) }
                    return d
                }
            }
            if let m = node.mirror {
                let flip = try mirror(m, values), once = layered
                layered = { p, body in min(once(p, body), once(flip(p), body)) }
            }
            guard node.frame == nil else { throw ShapeError("engrave y emboss van en el sistema del modelo: no admiten frame") }
            return Piece(operation: node.shape == .emboss ? .add : .cut, field: layered, center: .zero, radius: .infinity, blend: 0, chamfer: false)
        }
        if let rep = node.repeat {
            let base = field
            let (nearest, reach) = try copies(rep, values, around: center)
            field = { p in
                var d = Double.greatestFiniteMagnitude
                nearest(p) { d = min(d, base($0)) }
                return d
            }
            center += reach.offset
            radius += reach.radius
        }
        if let m = node.mirror {
            let base = field, flip = try mirror(m, values)
            field = { min(base($0), base(flip($0))) }
            let other = flip(center)
            radius += simd_distance(center, other) / 2
            center = (center + other) / 2
        }
        if let f = node.frame {
            let (rotation, origin) = try placement(f, values)
            let base = field, inverse = rotation.transpose
            field = { base(inverse * ($0 - origin)) }
            center = rotation * center + origin
        }
        let blend = try number(node.blend, 0)
        guard blend >= 0 else { throw ShapeError("blend no puede ser negativo") }
        let final = field
        return Piece(operation: node.op ?? .add, field: { p, _ in final(p) }, center: center, radius: radius * 1.0001 + 1e-6,
                     blend: blend, chamfer: node.chamfer ?? false)
    }

    static func mirror(_ m: ShapeModel.Mirror, _ values: [String: Double]) throws -> @Sendable (SIMD3<Double>) -> SIMD3<Double> {
        guard let k = ["x", "y", "z"].firstIndex(of: m.axis) else { throw ShapeError("mirror: x, y o z") }
        let at = try m.at?.resolve(values) ?? 0
        return { p in var q = p; q[k] = 2 * at - q[k]; return q }
    }

    typealias Nearest = @Sendable (SIMD3<Double>, (SIMD3<Double>) -> Void) -> Void

    /// Para un punto, sus posiciones respecto a las copias más cercanas (basta con mirar esas).
    static func copies(_ r: ShapeModel.Repeat, _ values: [String: Double], around c: SIMD3<Double>) throws
        -> (Nearest, (offset: SIMD3<Double>, radius: Double)) {
        guard let n0 = r.count.first, r.count.allSatisfy({ $0 >= 1 && $0 <= 2000 }) else { throw ShapeError("repeat.count tiene que ser ≥ 1") }
        if let polar = r.polar {
            guard let k = ["x", "y", "z"].firstIndex(of: polar) else { throw ShapeError("repeat.polar: x, y o z") }
            let pivot = try r.center.map { try vector3($0, values, "repeat.center") } ?? .zero
            var axis = SIMD3<Double>.zero
            axis[k] = 1
            let step = 2 * Double.pi / Double(n0), a = (k + 1) % 3, b = (k + 2) % 3
            let base = atan2(c[b] - pivot[b], c[a] - pivot[a])
            let turn = axis
            return ({ p, visit in
                let q = p - pivot
                let i = ((atan2(q[b], q[a]) - base) / step).rounded()
                for j in -1...1 { visit(simd_quatd(angle: -(i + Double(j)) * step, axis: turn).act(q) + pivot) }
            }, (pivot + axis * simd_dot(c - pivot, axis) - c, simd_length((c - pivot) - axis * simd_dot(c - pivot, axis))))
        }
        guard let steps = r.step, (1...2).contains(steps.count), r.count.count == steps.count else {
            throw ShapeError("repeat: step con uno o dos vectores [x, y, z] y count con el mismo número de valores")
        }
        let s0 = try vector3(steps[0], values, "repeat.step[0]"), s1 = try steps.count == 2 ? vector3(steps[1], values, "repeat.step[1]") : .zero
        let n1 = steps.count == 2 ? r.count[1] : 1
        let limit = try r.maxRadius?.resolve(values) ?? .infinity
        let g00 = simd_dot(s0, s0), g01 = simd_dot(s0, s1), g11 = simd_dot(s1, s1), det = g00 * g11 - g01 * g01
        guard g00 > 1e-12, n1 == 1 || det > 1e-9 else { throw ShapeError("repeat.step no vale (vector nulo o paralelos)") }
        let two = n1 > 1, h0 = Double(n0 - 1) / 2, h1 = Double(n1 - 1) / 2
        // Copias que existen (con max_radius, solo las de dentro).
        var reach = 0.0
        for i in 0..<n0 { for j in 0..<n1 {
            let l = simd_length(s0 * (Double(i) - h0) + s1 * (Double(j) - h1))
            if l <= limit { reach = max(reach, l) }
        } }
        return ({ p, visit in
            let q = p - c
            let a = simd_dot(q, s0), b = simd_dot(q, s1)
            let x = two ? (a * g11 - b * g01) / det : a / g00, y = two ? (b * g00 - a * g01) / det : 0
            let i0 = (x + h0).rounded(), j0 = (y + h1).rounded()
            for dj in two ? -1...1 : 0...0 { for di in -1...1 {
                let i = min(max(i0 + Double(di), 0), Double(n0 - 1)) - h0, j = min(max(j0 + Double(dj), 0), Double(n1 - 1)) - h1
                let offset = s0 * i + s1 * j
                if simd_length(offset) <= limit { visit(p - offset) }
            } }
        }, (.zero, reach))
    }

    /// Cono truncado con tapas entre `a` y `b`, crecido `r` (exacto).
    static func cone(_ a: SIMD3<Double>, _ b: SIMD3<Double>, _ ra: Double, _ rb: Double, _ r: Double) -> Field {
        let ab = b - a, baba = simd_dot(ab, ab), rba = rb - ra, k = rba * rba + baba
        return { p in
            let pa = p - a
            let papa = simd_dot(pa, pa), paba = simd_dot(pa, ab) / baba
            let x = max(0, papa - paba * paba * baba).squareRoot()
            let cax = max(0, x - (paba < 0.5 ? ra : rb)), cay = abs(paba - 0.5) - 0.5
            let f = min(1, max(0, (rba * (x - ra) + paba * baba) / k))
            let cbx = x - ra - f * rba, cby = paba - f
            let s: Double = cbx < 0 && cay < 0 ? -1 : 1
            return s * min(cax * cax + cay * cay * baba, cbx * cbx + cby * cby * baba).squareRoot() - r
        }
    }
}

// MARK: - Contornos en 2D

/// Polígono simple con distancia con signo exacta.
struct Polygon: Sendable {
    var a: [SIMD2<Double>]
    var e: [SIMD2<Double>]
    var inverse: [Double]
    var counts: [Bool]
    var round: Double

    /// - Parameter skipAxis: en una pieza de revolución, los tramos sobre el eje no son superficie.
    init(_ input: [SIMD2<Double>], round: Double = 0, skipAxis: Bool = false) {
        let p = round > 0 ? Self.inset(input, round, keepAxis: skipAxis) : input
        self.round = round
        a = p
        e = p.indices.map { p[($0 + 1) % p.count] - p[$0] }
        inverse = e.map { 1 / max(simd_length_squared($0), 1e-18) }
        counts = p.indices.map { !(skipAxis && p[$0].x < 1e-6 && p[($0 + 1) % p.count].x < 1e-6) }
    }

    func distance(_ q: SIMD2<Double>) -> Double {
        var best = Double.greatestFiniteMagnitude, inside = false
        for i in a.indices {
            let w = q - a[i], d = e[i]
            if counts[i] {
                let r = w - d * min(1, max(0, simd_dot(w, d) * inverse[i]))
                best = min(best, simd_length_squared(r))
            }
            let y0 = a[i].y, y1 = y0 + d.y
            if (y0 > q.y) != (y1 > q.y), q.x < a[i].x + (q.y - y0) / d.y * d.x { inside.toggle() }
        }
        return (inside ? -best.squareRoot() : best.squareRoot()) - round
    }

    static func area(_ p: [SIMD2<Double>]) -> Double {
        p.indices.reduce(0) { s, i in let b = p[(i + 1) % p.count]; return s + p[i].x * b.y - b.x * p[i].y } / 2
    }

    /// Contorno metido `r` hacia dentro (a inglete); luego se crece `r` y las esquinas quedan redondas.
    static func inset(_ input: [SIMD2<Double>], _ r: Double, keepAxis: Bool = false) -> [SIMD2<Double>] {
        let p = area(input) > 0 ? input : input.reversed(), n = p.count
        return (0..<n).map { i in
            let u = p[i] - p[(i + n - 1) % n], v = p[(i + 1) % n] - p[i]
            guard simd_length(u) > 1e-12, simd_length(v) > 1e-12 else { return p[i] }
            // Los tramos sobre el eje no se meten.
            func normal(_ d: SIMD2<Double>, _ from: SIMD2<Double>, _ to: SIMD2<Double>) -> (SIMD2<Double>, Double) {
                let t = simd_normalize(d)
                return (SIMD2(-t.y, t.x), keepAxis && from.x < 1e-6 && to.x < 1e-6 ? 0 : r)
            }
            let (n1, r1) = normal(u, p[(i + n - 1) % n], p[i]), (n2, r2) = normal(v, p[i], p[(i + 1) % n])
            let det = n1.x * n2.y - n1.y * n2.x
            guard abs(det) > 1e-6 else { return p[i] + n1 * max(r1, r2) }
            let d = SIMD2((r1 * n2.y - r2 * n1.y) / det, (n1.x * r2 - n2.x * r1) / det)
            let l = simd_length(d)
            return p[i] + (l > 8 * r ? d * (8 * r / l) : d)
        }
    }
}

/// Un `Profile` resuelto: distancia en 2D y círculo que lo contiene.
struct ShapeProfile: Sendable {
    var distance: @Sendable (SIMD2<Double>) -> Double
    var center: SIMD2<Double>
    var radius: Double

    init(_ p: ShapeModel.Profile, _ values: [String: Double]) throws {
        func number(_ n: ShapeNumber?, _ fallback: Double) throws -> Double { try n?.resolve(values) ?? fallback }
        let kinds = [p.polygon != nil, p.rect != nil, p.circle != nil, p.slot != nil, p.path != nil || p.paths != nil, p.text != nil].filter { $0 }.count
        guard kinds == 1 else { throw ShapeError("profile: exactamente uno de polygon, rect, circle, slot, path/paths o text") }
        if p.polygon != nil || p.rect != nil {
            let corner = try number(p.round, 0)
            let points = try Self.boundary(p, values)
            let shape = Polygon(points, round: corner)
            distance = { shape.distance($0) }
            (center, radius) = Self.circle(points)
        } else if let circle = p.circle {
            let v = try ShapeSolid.vector(circle, 3, values, "circle [cu, cv, r]")
            guard v[2] > 0 else { throw ShapeError("circle: el radio tiene que ser positivo") }
            let c = SIMD2(v[0], v[1]), r = v[2]
            distance = { simd_distance($0, c) - r }
            (center, radius) = (c, r)
        } else if let slot = p.slot {
            let v = try ShapeSolid.vector(slot, 5, values, "slot [u0, v0, u1, v1, ancho]")
            guard v[4] > 0 else { throw ShapeError("slot: el ancho tiene que ser positivo") }
            let line = Lines([[SIMD2(v[0], v[1]), SIMD2(v[2], v[3])]]), half = v[4] / 2
            distance = { line.distance($0) - half }
            (center, radius) = (line.center, line.radius + half)
        } else if let text = p.text {
            let at = try ShapeSolid.vector(p.at, 2, values, "at (esquina del texto)"), height = try number(p.height, 0)
            guard height > 0 else { throw ShapeError("text necesita height (alto de las mayúsculas, mm)") }
            let shape = try Glyphs(text, font: p.font, height: height, at: SIMD2(at[0], at[1]), angle: try number(p.angle, 0), flip: p.flip ?? false)
            distance = { shape.distance($0) }
            (center, radius) = (shape.center, shape.radius)
        } else {
            var lines = try (p.paths ?? []).enumerated().map { i, l in try ShapeSolid.points(l, values, "paths[\(i)]") }
            if let path = p.path { lines.append(try ShapeSolid.points(path, values, "path")) }
            guard lines.allSatisfy({ $0.count >= 2 }) else { throw ShapeError("cada línea necesita al menos 2 puntos") }
            if p.closed == true { lines = lines.map { $0 + [$0[0]] } }
            let half = try number(p.width, 0) / 2
            guard half > 0 else { throw ShapeError("path necesita width (ancho de la línea, mm)") }
            let shape = Lines(lines)
            distance = { shape.distance($0) - half }
            (center, radius) = (shape.center, shape.radius + half)
        }
        guard radius.isFinite, radius > 0 else { throw ShapeError("profile sin tamaño") }
    }

    /// Puntos del borde (para `hull` y polígonos).
    static func boundary(_ p: ShapeModel.Profile, _ values: [String: Double]) throws -> [SIMD2<Double>] {
        if let polygon = p.polygon {
            guard polygon.count >= 3 else { throw ShapeError("polygon necesita al menos 3 puntos") }
            let points = try ShapeSolid.points(polygon, values, "polygon")
            guard abs(Polygon.area(points)) > 1e-6 else { throw ShapeError("polygon no encierra área") }
            return points
        }
        if let rect = p.rect {
            let v = try ShapeSolid.vector(rect, 4, values, "rect [cu, cv, ancho, alto]")
            guard v[2] > 0, v[3] > 0 else { throw ShapeError("rect: ancho y alto tienen que ser positivos") }
            let a = (try p.angle?.resolve(values) ?? 0) * .pi / 180
            return [SIMD2(-1.0, -1.0), SIMD2(1, -1), SIMD2(1, 1), SIMD2(-1, 1)].map { s in
                let q = s * SIMD2(v[2], v[3]) / 2
                return SIMD2(v[0] + q.x * cos(a) - q.y * sin(a), v[1] + q.x * sin(a) + q.y * cos(a))
            }
        }
        if let circle = p.circle {
            let v = try ShapeSolid.vector(circle, 3, values, "circle [cu, cv, r]")
            guard v[2] > 0 else { throw ShapeError("circle: el radio tiene que ser positivo") }
            let n = 64
            return (0..<n).map { i in
                let t = 2 * Double.pi * Double(i) / Double(n)
                return SIMD2(v[0] + v[2] * cos(t), v[1] + v[2] * sin(t))
            }
        }
        throw ShapeError("en hull el contorno tiene que ser polygon, rect o circle")
    }

    static func circle(_ p: [SIMD2<Double>]) -> (SIMD2<Double>, Double) {
        let lo = p.reduce(SIMD2(repeating: Double.infinity), simd_min), hi = p.reduce(SIMD2(repeating: -Double.infinity), simd_max)
        let c = (lo + hi) / 2
        return (c, p.map { simd_distance($0, c) }.max() ?? 0)
    }

    struct Lines: Sendable {
        var a: [SIMD2<Double>] = [], e: [SIMD2<Double>] = [], inverse: [Double] = []
        var center: SIMD2<Double>, radius: Double
        init(_ lines: [[SIMD2<Double>]]) {
            for l in lines { for i in 0..<(l.count - 1) {
                a.append(l[i]); e.append(l[i + 1] - l[i]); inverse.append(1 / max(simd_length_squared(l[i + 1] - l[i]), 1e-18))
            } }
            (center, radius) = ShapeProfile.circle(lines.flatMap { $0 })
        }
        func distance(_ q: SIMD2<Double>) -> Double {
            var best = Double.greatestFiniteMagnitude
            for i in a.indices {
                let w = q - a[i]
                best = min(best, simd_length_squared(w - e[i] * min(1, max(0, simd_dot(w, e[i]) * inverse[i]))))
            }
            return best.squareRoot()
        }
    }

    /// Texto como contornos (regla par-impar: los huecos de las letras quedan huecos).
    struct Glyphs: Sendable {
        var loops: [(points: Polygon, lo: SIMD2<Double>, hi: SIMD2<Double>)] = []
        var center = SIMD2<Double>.zero, radius = 0.0

        init(_ text: String, font name: String?, height: Double, at: SIMD2<Double>, angle: Double, flip: Bool) throws {
            guard !text.isEmpty, text.count <= 80 else { throw ShapeError("text: entre 1 y 80 caracteres") }
            let font = CTFontCreateWithName((name ?? "Helvetica-Bold") as CFString, 100, nil)
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
            ]))
            let s = height / max(1, Double(CTFontGetCapHeight(font)))
            let turn = angle * .pi / 180, width = CTLineGetTypographicBounds(line, nil, nil, nil)
            var all: [SIMD2<Double>] = []
            for run in CTLineGetGlyphRuns(line) as! [CTRun] {
                let n = CTRunGetGlyphCount(run)
                var glyphs = [CGGlyph](repeating: 0, count: n), positions = [CGPoint](repeating: .zero, count: n)
                CTRunGetGlyphs(run, CFRange(location: 0, length: 0), &glyphs)
                CTRunGetPositions(run, CFRange(location: 0, length: 0), &positions)
                let runFont = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName as String].map { $0 as! CTFont } ?? font
                for i in 0..<n {
                    guard let path = CTFontCreatePathForGlyph(runFont, glyphs[i], nil) else { continue }
                    for loop in Self.flatten(path) where loop.count >= 3 {
                        let points = loop.map { p -> SIMD2<Double> in
                            var x = Double(p.x + positions[i].x)
                            if flip { x = width - x }
                            let q = SIMD2(x, Double(p.y + positions[i].y)) * s
                            return at + SIMD2(q.x * cos(turn) - q.y * sin(turn), q.x * sin(turn) + q.y * cos(turn))
                        }
                        loops.append((Polygon(points), points.reduce(points[0], simd_min), points.reduce(points[0], simd_max)))
                        all += points
                    }
                }
            }
            guard !all.isEmpty else { throw ShapeError("text «\(text)» no tiene letras que dibujar") }
            (center, radius) = ShapeProfile.circle(all)
        }

        func distance(_ q: SIMD2<Double>) -> Double {
            var best = Double.greatestFiniteMagnitude, inside = false
            for l in loops {
                let out = simd_length(simd_max(simd_max(l.lo - q, q - l.hi), .zero))
                if out > best { continue }
                let d = l.points.distance(q)
                if d < 0 { inside.toggle() }
                best = min(best, abs(d))
            }
            return inside ? -best : best
        }

        static func flatten(_ path: CGPath) -> [[CGPoint]] {
            var loops: [[CGPoint]] = [], current: [CGPoint] = []
            path.applyWithBlock { element in
                let e = element.pointee, p = e.points
                switch e.type {
                case .moveToPoint:
                    if current.count > 1 { loops.append(current) }
                    current = [p[0]]
                case .addLineToPoint: current.append(p[0])
                case .addQuadCurveToPoint:
                    guard let a = current.last else { return }
                    for k in 1...6 {
                        let t = CGFloat(k) / 6, u = 1 - t
                        current.append(CGPoint(x: u * u * a.x + 2 * u * t * p[0].x + t * t * p[1].x, y: u * u * a.y + 2 * u * t * p[0].y + t * t * p[1].y))
                    }
                case .addCurveToPoint:
                    guard let a = current.last else { return }
                    for k in 1...8 {
                        let t = CGFloat(k) / 8, u = 1 - t
                        let c0 = u * u * u, c1 = 3 * u * u * t, c2 = 3 * u * t * t, c3 = t * t * t
                        current.append(CGPoint(x: c0 * a.x + c1 * p[0].x + c2 * p[1].x + c3 * p[2].x,
                                               y: c0 * a.y + c1 * p[0].y + c2 * p[1].y + c3 * p[2].y))
                    }
                case .closeSubpath:
                    if current.count > 1 { loops.append(current) }
                    current = []
                @unknown default: break
                }
            }
            if current.count > 1 { loops.append(current) }
            return loops
        }
    }
}

// MARK: - Envolvente convexa

enum ConvexHull {
    struct Face: Sendable { var normal: SIMD3<Double>; var offset: Double }

    /// Planos de la envolvente convexa de unos puntos (incremental; de sobra para unos cientos).
    static func planes(_ input: [SIMD3<Double>]) throws -> [Face] {
        var points: [SIMD3<Double>] = []
        let lo = input.reduce(SIMD3(repeating: Double.infinity), simd_min), hi = input.reduce(SIMD3(repeating: -Double.infinity), simd_max)
        let eps = max(1e-9, simd_length(hi - lo) * 1e-9)
        for p in input where !points.contains(where: { simd_distance($0, p) < eps * 10 }) { points.append(p) }
        guard points.count >= 4, points.count <= 1500 else { throw ShapeError("hull: hacen falta entre 4 y 1500 puntos distintos") }
        // Tetraedro inicial.
        let a = points[0]
        let b = points.max { simd_distance($0, a) < simd_distance($1, a) }!
        let c = points.max { simd_length(simd_cross($0 - a, b - a)) < simd_length(simd_cross($1 - a, b - a)) }!
        let n0 = simd_cross(b - a, c - a)
        guard simd_length(n0) > eps else { throw ShapeError("hull: los puntos están en una línea") }
        let d = points.max { abs(simd_dot($0 - a, n0)) < abs(simd_dot($1 - a, n0)) }!
        guard abs(simd_dot(d - a, simd_normalize(n0))) > eps * 100 else { throw ShapeError("hull: las secciones están en el mismo plano") }
        let inside = (a + b + c + d) / 4
        struct Triangle { var v: SIMD3<Int>; var n: SIMD3<Double>; var o: Double }
        func make(_ i: Int, _ j: Int, _ k: Int) -> Triangle? {
            let n = simd_cross(points[j] - points[i], points[k] - points[i]), l = simd_length(n)
            guard l > 1e-14 else { return nil }
            let u = n / l, o = simd_dot(u, points[i])
            return simd_dot(u, inside) <= o ? Triangle(v: [i, j, k], n: u, o: o) : Triangle(v: [i, k, j], n: -u, o: -o)
        }
        let s = [a, b, c, d].map { q in points.firstIndex { simd_distance($0, q) < eps }! }
        var faces = [make(s[0], s[1], s[2]), make(s[0], s[1], s[3]), make(s[0], s[2], s[3]), make(s[1], s[2], s[3])].compactMap { $0 }
        for i in points.indices where !s.contains(i) {
            let p = points[i]
            let visible = faces.filter { simd_dot($0.n, p) - $0.o > eps * 10 }
            guard !visible.isEmpty else { continue }
            var edges: Set<SIMD2<Int>> = []
            for f in visible { for (x, y) in [(f.v.x, f.v.y), (f.v.y, f.v.z), (f.v.z, f.v.x)] {
                if edges.remove(SIMD2(y, x)) == nil { edges.insert(SIMD2(x, y)) }
            } }
            faces.removeAll { simd_dot($0.n, p) - $0.o > eps * 10 }
            faces += edges.compactMap { make($0.x, $0.y, i) }
        }
        // Una cara plana por plano (los triángulos coplanarios repetidos solo costarían tiempo).
        var out: [Face] = []
        for f in faces where !out.contains(where: { simd_dot($0.normal, f.n) > 1 - 1e-10 && abs($0.offset - f.o) < 1e-6 }) {
            out.append(Face(normal: f.n, offset: f.o))
        }
        return out
    }
}
