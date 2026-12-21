import Foundation
import ScanCore
import simd

/// What gets fitted to the photos: a surface that can be moved with parameters (or none, if it is a mesh).
public protocol FitSurface: Sendable {
    associatedtype Field: DistanceField
    var field: Field { get }
    var parameterCount: Int { get }
    /// How much the distance at a point changes per unit of each parameter.
    func derivatives(_ p: SIMD3<Double>, value: Double, into out: inout [Double])
    /// Copy for one thread (see `DistanceField.independent`); without `linear` the derivatives are not needed.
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

/// A shape model with the parameters being fitted and, for each one, the model with that parameter slightly changed.
public struct ModelSurface: FitSurface {
    public let field: ShapeSolid
    /// With each parameter slightly larger and slightly smaller. Both sides are needed: at a sharp edge (and the outline of
    /// a faceted part is almost all edges) a one-sided change comes out biased, and the fit dragged all the dimensions
    /// along at once.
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
            // At the limit of what is possible (a radius reaching zero) only one side remains.
            let step = 0.01, up = solid(step), down = solid(-step)
            guard up != nil || down != nil else { throw ShapeError("parameter \(name) cannot be moved") }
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

/// Fits a part, the cameras and the sheet to what is seen in the photos.
///
/// For each point of the part's real outline in a photo there is a ray that, in reality, grazes it. The error is the
/// distance (mm) between that ray and the surface: negative if the ray goes through the part (excess), positive if it
/// passes by (missing). It is minimized by moving the model's dimensions and each camera a little, all at once; the corners
/// of the sheet's codes, if visible, anchor the cameras. Points that are far off (a mask that swallowed a cable) do not
/// count.
public enum PhotoFit {
    public struct Options: Sendable {
        public var iterations = 24
        public var moveCameras = true
        public var useSheet = true
        /// Error (mm) beyond which a point stops counting, at the start and at the end.
        public var startTolerance = 6.0
        public var endTolerance = 1.0
        /// How far off RealityKit may have been on each camera.
        public var cameraTurn = 0.01
        public var cameraShift = 2.0
        /// The points of an outline are wrong together (the mask, the blur, the shadow): each photo counts as this many
        /// independent points. Counting them all, those common errors stretched the whole scene: the width of the part
        /// changed by 3% just with more iterations.
        public var independentPoints = 12.0
        /// Fit the optical center and focal length of each camera (the same in all its photos). The iPhone gives the exact
        /// center of the photo as the optical center of the front camera, which is a placeholder value: on the test one it
        /// is 25 pixels off, and without correcting it the whole part shifted by millimeters to compensate.
        public var fitLens = true
        /// Slack of the optical center (fraction of the long side) and of the focal length (fraction of its value).
        public var lensCenter = 0.015
        /// Not much: focal length, part size and distance compensate for one another, and with slack an error anywhere
        /// ended up changing the scale.
        public var lensFocal = 0.005
        /// The part was resting on the sheet: its lowest point touches the plane of the codes.
        public var restsOnSheet = true
        /// Up to this height above the sheet (mm) the outline barely counts: the shadow and the contact distort it.
        public var shadowBand = 4.0
        public init() {}
    }

    /// Motion of a camera (mm, STL system): x → R·x + t.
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

    /// Correction of the optics: center (pixels) and focal length (1 = the one given by the iPhone).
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
        /// Median of |error| and the error that 9 out of 10 points stay within (mm), excluding the discarded ones.
        public var median = 0.0
        public var p90 = 0.0
        /// Signed median: + the part falls short against the photos, − it is in excess.
        public var bias = 0.0
        /// Share of the points that do not match anything (bad mask or something the model is missing).
        public var discarded = 0.0
        public var points = 0
        public var photos = 0
        /// Corners of the sheet's codes: median error (mm) at the part's distance.
        public var sheet: Double?
    }

    /// Spot where several photos agree that the part is missing something or has something extra.
    public struct Zone: Sendable, Equatable {
        public var id = ""
        public var center: SIMD3<Double>
        public var radius: Double
        /// mm: + material is missing (the photo shows something the part does not have), − excess.
        public var error: Double
        public var photos: [Int]
        public var text: String {
            String(format: "%@ at (%.1f, %.1f, %.1f), radius %.0f mm: ", id, center.x, center.y, center.z, radius)
                + String(format: error > 0 ? "missing %.1f mm" : "%.1f mm in excess", abs(error))
                + " according to \(photos.count) photos (#\(photos.prefix(4).map(String.init).joined(separator: ", #")))"
        }
    }

    public struct Result: Sendable {
        public var values: [Double]
        /// Uncertainty of each parameter (mm or degrees).
        public var sigmas: [Double]
        /// What the photos know about the parameters (information matrix, by rows).
        public var information: [Double]
        public var moves: [Int: Move]
        public var before: Stats
        public var after: Stats
        public var zones: [Zone]
        /// The sheet after the fit: height under the part (mm, STL system) and tilt (degrees). The base of a part resting
        /// on it is there.
        public var sheetHeight: Double?
        public var sheetTilt: Double?
        /// How far the sheet has moved from its starting place (the one given by the scale).
        public var sheetMove: Move?
        /// Error per photo (median of |error|, mm), from worst to best.
        public var worstPhotos: [(index: Int, median: Double, discarded: Double)]
        public var iterations: Int
    }

    /// Corners of sheet codes seen in a photo.
    public struct SheetView: Sendable {
        public var index: Int
        public var corners: [(sheet: SIMD2<Double>, pixel: SIMD2<Double>)]
    }
    /// The sheet and where it is (STL system): X = R·(x, y, 0) + t.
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

    /// Point of the ray closest to the surface (or deepest, if it goes through it).
    @inline(__always) static func closest<F: DistanceField>(_ f: F, _ ray: Ray) -> (value: Double, t: Double) {
        let mid = simd_dot(f.center - ray.origin, ray.direction)
        // Outside the part's sphere there is nothing: the chord is enough.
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
        // Between two samples there may be a closer point: it is checked where one fits.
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

    /// An outline point already compared with the surface.
    struct Sample { var error: Double; var weight: Double; var point: SIMD3<Double> }

    /// What a photo contributes to the equations.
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

    /// The sheet can barely change size: it is what gives the scale.
    private static let sigmaContour = 0.25, sigmaSheet = 0.35, sheetStretch = 0.002

    /// - Parameters:
    ///   - make: the surface for given parameter values.
    ///   - initial, spreads: starting value and slack of each parameter.
    ///   - placement: the ones that only place the part (origin and rotations). The uncertainty of the others is given with
    ///     the part held still: that all of it may be 1 mm further over does not make its length uncertain.
    ///   - moves, sheetMove: cameras and sheet as they ended up in the previous fit.
    public static func solve<S: FitSurface>(contours: [PhotoContour], cameras: [PartCamera], sheet: Sheet? = nil,
                                            initial: [Double] = [], spreads: [Double] = [], limit: @Sendable ([Double]) -> [Double] = { $0 },
                                            placement: Set<Int> = [], moves start: [Int: Move] = [:], sheetMove: Move? = nil, options: Options = Options(),
                                            progress: (@Sendable (Int, [Double], Stats) -> Void)? = nil,
                                            make: @Sendable ([Double]) throws -> S) throws -> Result {
        let byIndex = Dictionary(cameras.map { ($0.shotIndex, $0) }, uniquingKeysWith: { a, _ in a })
        let views = contours.compactMap { c in byIndex[c.index].map { (contour: c, camera: $0) } }
        guard views.count >= 4 else { throw ShapeError("at least 4 aligned photos with the part cut out are needed (there are \(views.count))") }
        let np = initial.count
        let sheetViews = options.useSheet ? Dictionary((sheet?.views ?? []).map { ($0.index, $0) }, uniquingKeysWith: { a, _ in a }) : [:]
        let useSheet = sheetViews.count >= 3
        // Photos from the same camera (same focal length, more or less, and same size): they share the optics correction.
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
        // Sheet: rotation and translation from its starting place, and horizontal and vertical stretch.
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

        /// Goes through all the photos; with `linear`, also the equations.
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
                        // The same pixel looks somewhere else if the optics change.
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
                    // Four corners of the same code are not four measurements either.
                    let s2 = sigmaSheet * sigmaSheet * max(1, Double(view.corners.count) / 6), tol = max(2.5, tolerance * 0.8)
                    for c in view.corners {
                        let X = corner(c.sheet, sheetPose)
                        guard let q = camera.pixel(X) else { continue }
                        let e = (q - c.pixel) * mmPerPixel, l = simd_length(e)
                        b.sheetErrors.append(l)
                        b.cost += loss(l, tol) / s2
                        let w = tukey(l, tol) / s2
                        guard linear, w > 0 else { continue }
                        // Numerical derivatives of the projection with respect to the point.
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

        /// How far the lowest point of the part is from the sheet (mm; negative if it goes through it), where, and its
        /// contribution.
        func contact(_ surface: S, _ sheetPose: (rotation: simd_quatd, translation: SIMD3<Double>, stretch: SIMD2<Double>), linear: Bool) -> Block? {
            guard useSheet, options.restsOnSheet else { return nil }
            let f = surface.field, ex = sheetPose.rotation.act([1, 0, 0]), ey = sheetPose.rotation.act([0, 1, 0]), n = sheetPose.rotation.act([0, 0, 1])
            let middle = f.center - n * simd_dot(f.center - sheetPose.translation, n)
            // The closest one gets to the part in the sheet's plane: sweep and refinement.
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
            // As firm as a sheet of paper, but without dragging the cameras if the model really is missing something
            // underneath (some legs): beyond a quarter of a millimeter it always pulls the same.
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

        /// Moving away from the starting point also has a cost.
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

        let report = 2.5 // mm: further off than this is not imprecision, it is something else
        var blocks = evaluate(surface, moves, lenses, sheetPose, tolerance: report, linear: false)
        let before = stats(blocks, tolerance: report)
        var tolerance = options.startTolerance
        // If it already fits well, there is no need to start so wide.
        if before.p90 < 1.5, before.discarded < 0.15 { tolerance = max(options.endTolerance, 2.5) }
        /// What is minimized at the end, to know whether one state is better than another.
        func objective() -> Double {
            evaluate(surface, moves, lenses, sheetPose, tolerance: options.endTolerance, linear: false).reduce(0) { $0 + $1.cost }
                + (contact(surface, sheetPose, linear: false)?.cost ?? 0) + priorCost(values, moves, lenses, sheetPose)
        }
        let first = (values, surface, moves, lenses, sheetPose, cost: objective())
        // Almost undamped from the start: damping badly splits the part's movement between its origin and its dimensions.
        var damping = 1e-7, iterations = 0
        var covariance = [Double](repeating: 0, count: np)

        for iteration in 0..<options.iterations where G > 0 || options.moveCameras {
            iterations = iteration + 1
            blocks = evaluate(surface, moves, lenses, sheetPose, tolerance: tolerance, linear: true)
            let touch = contact(surface, sheetPose, linear: true)
            let cost = blocks.reduce(0) { $0 + $1.cost } + (touch?.cost ?? 0) + priorCost(values, moves, lenses, sheetPose)
            var improved = false, moving = false
            for _ in 0..<5 {
                // Each camera is solved separately (Schur complement): the large system only has the parameters.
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
                    blocks[k].bc = b.bc // without touching: the prior is added on each attempt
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
                    // Relative to the already corrected focal length.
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

        // With few photos, widening the tolerance can lead to a worse place than the starting one: in that case nothing is
        // changed.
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
        // A photo with half its silhouette out of place has a bad mask: it has no say on what the part is missing.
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

    /// Rotation (vector) and translation of the pivot of a motion.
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

    /// Groups the points that do not fit: only what several photos see in the same spot counts.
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
            // What each photo sees at its worst point, and from that the median.
            let peaks = photos.values.map { $0.map { samples[$0].sample.error }.max { abs($0) < abs($1) }! }.sorted()
            out.append(Zone(center: c, radius: far[far.count * 9 / 10], error: peaks[peaks.count / 2],
                            photos: photos.sorted { ($0.value.count, $1.key) > ($1.value.count, $0.key) }.map(\.key)))
        }
        out.sort { abs($0.error) * Double($0.photos.count) > abs($1.error) * Double($1.photos.count) }
        return out.prefix(12).enumerated().map { i, z in var z = z; z.id = "M\(i + 1)"; return z }
    }
}

/// 6 × 6 matrix of a camera.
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
