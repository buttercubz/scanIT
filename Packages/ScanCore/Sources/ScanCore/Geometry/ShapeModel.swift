import Foundation
import simd

/// Una pieza descrita con formas exactas (prismas, cilindros, conos, cuerpos de revolución, grabados, texto…) y medidas
/// con nombre. Es lo contrario de una malla escaneada: caras planas de verdad, aristas vivas, y para retocar la pieza
/// basta con cambiar un número. Lo escribe la IA (o una persona) mirando las fotos; el motor ajusta los parámetros a ellas.
///
/// Milímetros, en el sistema del STL. Las partes se aplican en orden: `add` une, `cut` resta, `intersect` recorta.
public struct ShapeModel: Codable, Sendable, Equatable {
    public var name: String?
    /// Sistema propio de la pieza dentro del STL: con él los planos xy/xz/yz quedan alineados con las caras de la pieza.
    public var frame: Frame?
    public var params: [String: Parameter]
    public var parts: [Node]
    /// Lo pone scanIT si la pieza cambió de escala o se volvió a reconstruir después de escribir el modelo: lleva sus
    /// números a los mm de ahora sin reescribirlos.
    public var base: Base?

    public struct Base: Codable, Sendable, Equatable {
        /// mm de ahora por cada mm escrito en el modelo.
        public var scale: Double
        /// Cuaternión (x, y, z, w) y desplazamiento.
        public var rotation: [Double]
        public var translation: [Double]
        public init(scale: Double, rotation: simd_quatd, translation: SIMD3<Double>) {
            self.scale = scale
            self.rotation = [rotation.imag.x, rotation.imag.y, rotation.imag.z, rotation.real]
            self.translation = [translation.x, translation.y, translation.z]
        }
        var quaternion: simd_quatd { simd_quatd(ix: rotation[0], iy: rotation[1], iz: rotation[2], r: rotation[3]) }
        var shift: SIMD3<Double> { SIMD3(translation[0], translation[1], translation[2]) }
        /// Primero esta y luego `next`.
        public func then(_ next: Base) -> Base {
            Base(scale: scale * next.scale, rotation: simd_normalize(next.quaternion * quaternion),
                 translation: next.scale * next.quaternion.act(shift) + next.shift)
        }
        public var isIdentity: Bool {
            abs(scale - 1) < 1e-7 && simd_length(shift) < 1e-5 && abs(abs(quaternion.real) - 1) < 1e-12
        }
    }

    public init(name: String? = nil, frame: Frame? = nil, params: [String: Parameter] = [:], parts: [Node]) {
        self.name = name
        self.frame = frame
        self.params = params
        self.parts = parts
    }

    private enum CodingKeys: String, CodingKey { case name, frame, params, parts, base }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decodeIfPresent(String.self, forKey: .name)
        frame = try c.decodeIfPresent(Frame.self, forKey: .frame)
        params = try c.decodeIfPresent([String: Parameter].self, forKey: .params) ?? [:]
        parts = try c.decode([Node].self, forKey: .parts)
        base = try c.decodeIfPresent(Base.self, forKey: .base)
        if let base, base.rotation.count != 4 || base.translation.count != 3 || !(base.scale > 0) { throw ShapeError("base no válida: quítala") }
    }

    public struct Parameter: Codable, Sendable, Equatable {
        public var value: Double
        /// Cuánto puede estar equivocado el valor de partida (mm o grados): el ajuste no se aleja mucho más.
        public var sigma: Double?
        public var min: Double?
        public var max: Double?
        /// `false`: no lo toca el ajuste (una medida que ya se sabe).
        public var fit: Bool?
        /// Qué es, para quien lo retoque a mano.
        public var note: String?

        public init(_ value: Double, sigma: Double? = nil, min: Double? = nil, max: Double? = nil, fit: Bool? = nil, note: String? = nil) {
            self.value = value; self.sigma = sigma; self.min = min; self.max = max; self.fit = fit; self.note = note
        }

        private enum CodingKeys: String, CodingKey { case value, sigma, min, max, fit, note }
        public init(from decoder: any Decoder) throws {
            // También vale un número suelto: "ancho": 41.4
            if let v = try? decoder.singleValueContainer().decode(Double.self) { self.init(v); return }
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.init(try c.decode(Double.self, forKey: .value), sigma: try c.decodeIfPresent(Double.self, forKey: .sigma),
                      min: try c.decodeIfPresent(Double.self, forKey: .min), max: try c.decodeIfPresent(Double.self, forKey: .max),
                      fit: try c.decodeIfPresent(Bool.self, forKey: .fit), note: try c.decodeIfPresent(String.self, forKey: .note))
        }

        public func clamped(_ v: Double) -> Double { Swift.min(self.max ?? .infinity, Swift.max(self.min ?? -.infinity, v)) }
        /// Holgura del valor de partida para el ajuste.
        public var spread: Double { Swift.max(1e-3, sigma ?? Swift.max(1, abs(value) * 0.1)) }
    }

    /// Origen y giros en grados: primero `roll` (eje x), luego `pitch` (eje y) y `yaw` (eje z).
    public struct Frame: Codable, Sendable, Equatable {
        public var origin: [ShapeNumber]?
        public var yaw: ShapeNumber?
        public var pitch: ShapeNumber?
        public var roll: ShapeNumber?
        public init(origin: [ShapeNumber]? = nil, yaw: ShapeNumber? = nil, pitch: ShapeNumber? = nil, roll: ShapeNumber? = nil) {
            self.origin = origin; self.yaw = yaw; self.pitch = pitch; self.roll = roll
        }
    }

    public enum Plane: String, Codable, Sendable, CaseIterable {
        case xy, xz, yz
        /// (u, v, n): coordenadas en el plano y la que sale de él.
        public func split(_ p: SIMD3<Double>) -> (SIMD2<Double>, Double) {
            switch self {
            case .xy: (SIMD2(p.x, p.y), p.z)
            case .xz: (SIMD2(p.x, p.z), p.y)
            case .yz: (SIMD2(p.y, p.z), p.x)
            }
        }
        public func split2(_ p: SIMD3<Double>) -> SIMD2<Double> { split(p).0 }
        public func join(_ q: SIMD2<Double>, _ n: Double) -> SIMD3<Double> {
            switch self {
            case .xy: SIMD3(q.x, q.y, n)
            case .xz: SIMD3(q.x, n, q.y)
            case .yz: SIMD3(n, q.x, q.y)
            }
        }
    }

    /// Contorno en 2D. Uno solo de: polygon, rect [cu, cv, ancho, alto], circle [cu, cv, r], slot [u0, v0, u1, v1, ancho],
    /// path (línea de `width` de ancho; `paths` para varias) o text.
    public struct Profile: Codable, Sendable, Equatable {
        public var polygon: [[ShapeNumber]]?
        public var rect: [ShapeNumber]?
        public var circle: [ShapeNumber]?
        public var slot: [ShapeNumber]?
        public var path: [[ShapeNumber]]?
        public var paths: [[[ShapeNumber]]]?
        public var width: ShapeNumber?
        public var closed: Bool?
        /// Radio de las esquinas (polygon y rect).
        public var round: ShapeNumber?
        /// Giro de rect y text (grados).
        public var angle: ShapeNumber?
        public var text: String?
        /// Esquina inferior izquierda del texto y alto de las mayúsculas.
        public var at: [ShapeNumber]?
        public var height: ShapeNumber?
        public var font: String?
        /// El texto se lee mirando desde el lado negativo de la normal (si no, sale en espejo).
        public var flip: Bool?
        public init(polygon: [[ShapeNumber]]? = nil, rect: [ShapeNumber]? = nil, circle: [ShapeNumber]? = nil, slot: [ShapeNumber]? = nil,
                    path: [[ShapeNumber]]? = nil, paths: [[[ShapeNumber]]]? = nil, width: ShapeNumber? = nil, closed: Bool? = nil,
                    round: ShapeNumber? = nil, angle: ShapeNumber? = nil, text: String? = nil, at: [ShapeNumber]? = nil,
                    height: ShapeNumber? = nil, font: String? = nil, flip: Bool? = nil) {
            self.polygon = polygon; self.rect = rect; self.circle = circle; self.slot = slot; self.path = path; self.paths = paths
            self.width = width; self.closed = closed; self.round = round; self.angle = angle; self.text = text; self.at = at
            self.height = height; self.font = font; self.flip = flip
        }
    }

    /// Una sección para `hull`: contorno convexo en un plano a la altura `at`.
    public struct Loop: Codable, Sendable, Equatable {
        public var plane: Plane
        public var at: ShapeNumber
        public var profile: Profile
        public init(plane: Plane, at: ShapeNumber, profile: Profile) { self.plane = plane; self.at = at; self.profile = profile }
    }

    public struct Taper: Codable, Sendable, Equatable {
        /// Escala [su, sv] del contorno en el extremo final respecto al inicial, alrededor de `center`, y desplazamiento.
        public var scale: [ShapeNumber]?
        public var center: [ShapeNumber]?
        public var shift: [ShapeNumber]?
        public init(scale: [ShapeNumber]? = nil, center: [ShapeNumber]? = nil, shift: [ShapeNumber]? = nil) {
            self.scale = scale; self.center = center; self.shift = shift
        }
    }

    public struct Mirror: Codable, Sendable, Equatable {
        public var axis: String
        public var at: ShapeNumber?
        public init(axis: String, at: ShapeNumber? = nil) { self.axis = axis; self.at = at }
        private enum CodingKeys: String, CodingKey { case axis, at }
        public init(from decoder: any Decoder) throws {
            if let s = try? decoder.singleValueContainer().decode(String.self) { self.init(axis: s); return }
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.init(axis: try c.decode(String.self, forKey: .axis), at: try c.decodeIfPresent(ShapeNumber.self, forKey: .at))
        }
    }

    /// Copias en rejilla (`step` con uno o dos vectores y `count` con cuántas, centradas en la forma) o en círculo (`polar`).
    public struct Repeat: Codable, Sendable, Equatable {
        public var count: [Int]
        public var step: [[ShapeNumber]]?
        /// Solo las copias cuyo desplazamiento no pase de este radio (rejillas redondas).
        public var maxRadius: ShapeNumber?
        /// Eje del giro: x, y o z, por `center`.
        public var polar: String?
        public var center: [ShapeNumber]?
        private enum CodingKeys: String, CodingKey { case count, step, maxRadius = "max_radius", polar, center }
        public init(count: [Int], step: [[ShapeNumber]]? = nil, maxRadius: ShapeNumber? = nil, polar: String? = nil, center: [ShapeNumber]? = nil) {
            self.count = count; self.step = step; self.maxRadius = maxRadius; self.polar = polar; self.center = center
        }
    }

    public enum Operation: String, Codable, Sendable, CaseIterable { case add, cut, intersect }
    public enum Kind: String, Codable, Sendable, CaseIterable {
        case box, sphere, cylinder, prism, revolve, hull, engrave, emboss, group
    }

    public struct Node: Codable, Sendable, Equatable {
        public var id: String?
        public var op: Operation?
        public var shape: Kind
        /// Radio del empalme con lo que ya hay (redondeado, o chaflán con `chamfer`).
        public var blend: ShapeNumber?
        public var chamfer: Bool?
        /// Redondeo de las aristas de la forma.
        public var round: ShapeNumber?
        public var center: [ShapeNumber]?
        public var size: [ShapeNumber]?
        public var from: [ShapeNumber]?
        public var to: [ShapeNumber]?
        public var r: ShapeNumber?
        public var r2: ShapeNumber?
        public var plane: Plane?
        /// Entre qué valores de la normal al plano está la forma (en `engrave`/`emboss`, a qué lado de la pieza).
        public var range: [ShapeNumber]?
        public var profile: Profile?
        public var taper: Taper?
        /// `revolve`: contorno [[radio, altura]…] alrededor de `axis` por `center`.
        public var outline: [[ShapeNumber]]?
        public var axis: String?
        public var loops: [Loop]?
        /// `engrave`: profundidad bajo la superficie; `emboss`: altura sobre ella.
        public var depth: ShapeNumber?
        public var parts: [Node]?
        public var frame: Frame?
        public var mirror: Mirror?
        public var `repeat`: Repeat?
        /// No se ve en las fotos: está puesto por suposición (se avisa a quien revise la pieza).
        public var assumed: Bool?
        public var note: String?

        public init(_ shape: Kind, id: String? = nil, op: Operation? = nil) { self.shape = shape; self.id = id; self.op = op }
    }

    // MARK: - Consultas

    public var values: [String: Double] { params.mapValues(\.value) }

    /// Parámetros que el ajuste puede mover, en orden estable.
    public var fittable: [String] { params.filter { $0.value.fit != false }.map(\.key).sorted() }

    /// Partes marcadas como supuestas (no vistas en las fotos).
    public var assumedParts: [String] {
        func walk(_ nodes: [Node]) -> [String] {
            nodes.enumerated().flatMap { i, n in
                (n.assumed == true ? [(n.id ?? "\(n.shape.rawValue) \(i + 1)") + (n.note.map { " (\($0))" } ?? "")] : []) + walk(n.parts ?? [])
            }
        }
        return walk(parts)
    }

    /// Lee el JSON que escribe la IA; el error dice en qué parte está el fallo.
    public static func parse(_ data: Data) throws -> ShapeModel {
        do {
            return try JSONDecoder().decode(ShapeModel.self, from: data)
        } catch let e as DecodingError {
            func path(_ c: DecodingError.Context) -> String {
                c.codingPath.map { $0.intValue.map { "[\($0)]" } ?? "." + $0.stringValue }.joined().trimmingCharacters(in: ["."])
            }
            switch e {
            case .keyNotFound(let k, let c): throw ShapeError("falta «\(k.stringValue)» en \(path(c).isEmpty ? "el modelo" : path(c))")
            case .typeMismatch(_, let c), .valueNotFound(_, let c), .dataCorrupted(let c):
                throw ShapeError("valor no válido en \(path(c).isEmpty ? "el modelo" : path(c)): \(c.debugDescription)")
            @unknown default: throw ShapeError("modelo no válido: \(e)")
            }
        }
    }

    public func json(pretty: Bool = true) throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = pretty ? [.sortedKeys, .withoutEscapingSlashes, .prettyPrinted] : [.sortedKeys, .withoutEscapingSlashes]
        return try e.encode(self)
    }
}
