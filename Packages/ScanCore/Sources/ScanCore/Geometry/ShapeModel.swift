import Foundation
import simd

/// A part described with exact shapes (prisms, cylinders, cones, bodies of revolution, engravings, text…) and named
/// dimensions. It is the opposite of a scanned mesh: truly flat faces, sharp edges, and to touch up the part you just
/// change a number. The AI (or a person) writes it looking at the photos; the engine fits the parameters to them.
///
/// Millimeters, in the STL frame. The parts are applied in order: `add` unions, `cut` subtracts, `intersect` trims.
public struct ShapeModel: Codable, Sendable, Equatable {
    public var name: String?
    /// The part's own frame inside the STL: with it the xy/xz/yz planes end up aligned with the faces of the part.
    public var frame: Frame?
    public var params: [String: Parameter]
    public var parts: [Node]
    /// scanIT sets it if the part changed scale or was reconstructed again after the model was written: it brings its
    /// numbers to today's mm without rewriting them.
    public var base: Base?

    public struct Base: Codable, Sendable, Equatable {
        /// Today's mm per each mm written in the model.
        public var scale: Double
        /// Quaternion (x, y, z, w) and offset.
        public var rotation: [Double]
        public var translation: [Double]
        public init(scale: Double, rotation: simd_quatd, translation: SIMD3<Double>) {
            self.scale = scale
            self.rotation = [rotation.imag.x, rotation.imag.y, rotation.imag.z, rotation.real]
            self.translation = [translation.x, translation.y, translation.z]
        }
        var quaternion: simd_quatd { simd_quatd(ix: rotation[0], iy: rotation[1], iz: rotation[2], r: rotation[3]) }
        var shift: SIMD3<Double> { SIMD3(translation[0], translation[1], translation[2]) }
        /// This one first and then `next`.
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
        if let base, base.rotation.count != 4 || base.translation.count != 3 || !(base.scale > 0) { throw ShapeError("invalid base: remove it") }
    }

    public struct Parameter: Codable, Sendable, Equatable {
        public var value: Double
        /// How wrong the starting value may be (mm or degrees): the fit does not move much further away.
        public var sigma: Double?
        public var min: Double?
        public var max: Double?
        /// `false`: the fit does not touch it (a measurement already known).
        public var fit: Bool?
        /// What it is, for whoever touches it up by hand.
        public var note: String?

        public init(_ value: Double, sigma: Double? = nil, min: Double? = nil, max: Double? = nil, fit: Bool? = nil, note: String? = nil) {
            self.value = value; self.sigma = sigma; self.min = min; self.max = max; self.fit = fit; self.note = note
        }

        private enum CodingKeys: String, CodingKey { case value, sigma, min, max, fit, note }
        public init(from decoder: any Decoder) throws {
            // A bare number also works: "width": 41.4
            if let v = try? decoder.singleValueContainer().decode(Double.self) { self.init(v); return }
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.init(try c.decode(Double.self, forKey: .value), sigma: try c.decodeIfPresent(Double.self, forKey: .sigma),
                      min: try c.decodeIfPresent(Double.self, forKey: .min), max: try c.decodeIfPresent(Double.self, forKey: .max),
                      fit: try c.decodeIfPresent(Bool.self, forKey: .fit), note: try c.decodeIfPresent(String.self, forKey: .note))
        }

        public func clamped(_ v: Double) -> Double { Swift.min(self.max ?? .infinity, Swift.max(self.min ?? -.infinity, v)) }
        /// Slack of the starting value for the fit.
        public var spread: Double { Swift.max(1e-3, sigma ?? Swift.max(1, abs(value) * 0.1)) }
    }

    /// Origin and rotations in degrees: first `roll` (x axis), then `pitch` (y axis) and `yaw` (z axis).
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
        /// (u, v, n): coordinates in the plane and the one coming out of it.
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

    /// 2D outline. A polygon or path point can be [u, v, r], a corner with its own radius. Only one of: polygon, rect [cu, cv, width, height], circle [cu, cv, r], slot [u0, v0, u1, v1, width],
    /// path (line `width` wide; `paths` for several) or text.
    public struct Profile: Codable, Sendable, Equatable {
        public var polygon: [[ShapeNumber]]?
        public var rect: [ShapeNumber]?
        public var circle: [ShapeNumber]?
        public var slot: [ShapeNumber]?
        public var path: [[ShapeNumber]]?
        public var paths: [[[ShapeNumber]]]?
        public var width: ShapeNumber?
        public var closed: Bool?
        /// Points of the polygon or line that are passed with a smooth curve.
        public var smooth: ShapeSmooth?
        /// Corner radius (polygon and rect).
        public var round: ShapeNumber?
        /// Rotation of rect and text (degrees).
        public var angle: ShapeNumber?
        public var text: String?
        /// Lower left corner of the text and height of the capitals.
        public var at: [ShapeNumber]?
        public var height: ShapeNumber?
        public var font: String?
        /// The text reads when looking from the negative side of the normal (otherwise, it comes out mirrored).
        public var flip: Bool?
        public init(polygon: [[ShapeNumber]]? = nil, rect: [ShapeNumber]? = nil, circle: [ShapeNumber]? = nil, slot: [ShapeNumber]? = nil,
                    path: [[ShapeNumber]]? = nil, paths: [[[ShapeNumber]]]? = nil, width: ShapeNumber? = nil, closed: Bool? = nil,
                    round: ShapeNumber? = nil, angle: ShapeNumber? = nil, text: String? = nil, at: [ShapeNumber]? = nil,
                    height: ShapeNumber? = nil, font: String? = nil, flip: Bool? = nil,
                    smooth: ShapeSmooth? = nil) {
            self.smooth = smooth
            self.polygon = polygon; self.rect = rect; self.circle = circle; self.slot = slot; self.path = path; self.paths = paths
            self.width = width; self.closed = closed; self.round = round; self.angle = angle; self.text = text; self.at = at
            self.height = height; self.font = font; self.flip = flip
        }
    }

    /// A section for `hull`: convex outline on a plane at height `at`.
    public struct Loop: Codable, Sendable, Equatable {
        public var plane: Plane
        public var at: ShapeNumber
        public var profile: Profile
        public init(plane: Plane, at: ShapeNumber, profile: Profile) { self.plane = plane; self.at = at; self.profile = profile }
    }

    public struct Taper: Codable, Sendable, Equatable {
        /// Scale [su, sv] of the outline at the final end relative to the initial one, around `center`, and offset.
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

    /// Copies in a grid (`step` with one or two vectors and `count` with how many, centered on the shape) or in a circle
    /// (`polar`).
    public struct Repeat: Codable, Sendable, Equatable {
        public var count: [Int]
        public var step: [[ShapeNumber]]?
        /// Only the copies whose offset does not exceed this radius (round grids).
        public var maxRadius: ShapeNumber?
        /// Rotation axis: x, y or z, through `center`.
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
        /// Radius of the joint with what is already there (rounded, or chamfer with `chamfer`).
        public var blend: ShapeNumber?
        public var chamfer: Bool?
        /// Rounding of the shape's edges.
        public var round: ShapeNumber?
        public var center: [ShapeNumber]?
        public var size: [ShapeNumber]?
        public var from: [ShapeNumber]?
        public var to: [ShapeNumber]?
        public var r: ShapeNumber?
        public var r2: ShapeNumber?
        public var plane: Plane?
        /// Between which values of the plane normal the shape lies (in `engrave`/`emboss`, on which side of the part).
        public var range: [ShapeNumber]?
        public var profile: Profile?
        public var taper: Taper?
        /// `revolve`: outline [[radius, height]…] around `axis` through `center`.
        public var outline: [[ShapeNumber]]?
        /// Points of `outline` that are passed with a smooth curve.
        public var smooth: ShapeSmooth?
        public var axis: String?
        public var loops: [Loop]?
        /// `engrave`: depth below the surface; `emboss`: height above it.
        public var depth: ShapeNumber?
        public var parts: [Node]?
        public var frame: Frame?
        public var mirror: Mirror?
        public var `repeat`: Repeat?
        /// Not visible in the photos: it is placed by assumption (whoever reviews the part is warned).
        public var assumed: Bool?
        public var note: String?

        public init(_ shape: Kind, id: String? = nil, op: Operation? = nil) { self.shape = shape; self.id = id; self.op = op }
    }

    // MARK: - Queries

    public var values: [String: Double] { params.mapValues(\.value) }

    /// Parameters the fit can move, in stable order.
    public var fittable: [String] { params.filter { $0.value.fit != false }.map(\.key).sorted() }

    /// Parts marked as assumed (not seen in the photos).
    public var assumedParts: [String] {
        func walk(_ nodes: [Node]) -> [String] {
            nodes.enumerated().flatMap { i, n in
                (n.assumed == true ? [(n.id ?? "\(n.shape.rawValue) \(i + 1)") + (n.note.map { " (\($0))" } ?? "")] : []) + walk(n.parts ?? [])
            }
        }
        return walk(parts)
    }

    /// Reads the JSON the AI writes; the error says which part has the fault.
    public static func parse(_ data: Data) throws -> ShapeModel {
        do {
            return try JSONDecoder().decode(ShapeModel.self, from: data)
        } catch let e as DecodingError {
            func path(_ c: DecodingError.Context) -> String {
                c.codingPath.map { $0.intValue.map { "[\($0)]" } ?? "." + $0.stringValue }.joined().trimmingCharacters(in: ["."])
            }
            switch e {
            case .keyNotFound(let k, let c): throw ShapeError("missing “\(k.stringValue)” in \(path(c).isEmpty ? "the model" : path(c))")
            case .typeMismatch(_, let c), .valueNotFound(_, let c), .dataCorrupted(let c):
                throw ShapeError("invalid value in \(path(c).isEmpty ? "the model" : path(c)): \(c.debugDescription)")
            @unknown default: throw ShapeError("invalid model: \(e)")
            }
        }
    }

    public func json(pretty: Bool = true) throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = pretty ? [.sortedKeys, .withoutEscapingSlashes, .prettyPrinted] : [.sortedKeys, .withoutEscapingSlashes]
        return try e.encode(self)
    }
}
