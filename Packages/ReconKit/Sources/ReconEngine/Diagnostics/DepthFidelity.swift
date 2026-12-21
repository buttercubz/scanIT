import Foundation
import ScanCore
import simd

/// La pieza que se imprime frente a lo que midió el sensor de profundidad (TrueDepth, LiDAR): dónde discrepan de forma
/// repetida. Es una segunda opinión independiente de las fotos, no una referencia más fina que ellas: promediando un escaneo
/// entero, TrueDepth se equivoca 0,5–0,7 mm (medido en la hoja, que es plana) y redondea los rincones.
public enum DepthFidelity {
    /// Por debajo de esto no se señala nada: es el error del sensor.
    public static let zoneThreshold = 2.0
    /// Junto a la hoja el sensor mezcla la pieza con el papel.
    public static let baseBand = 8.0

    /// Un mapa de profundidad con su cámara (en el sistema de `points`, mm).
    struct DepthView: Sendable {
        var camera: PartCamera
        /// Distancia a lo largo del eje óptico, en la unidad del sensor (m). ≤ 0 o no finito = sin dato.
        var values: [Float]
        var width: Int
        var height: Int
    }

    public struct Zone: Sendable, Equatable {
        public var id: String
        /// Centro en el sistema del STL (mm).
        public var center: SIMD3<Double>
        public var radius: Double
        /// mm a lo largo de la normal: > 0 la malla sobresale de lo que midió el sensor; < 0 el sensor ve superficie por fuera.
        public var deviation: Double
        public var photos: Int
        /// Por qué desconfiar de esta zona (rincón, contacto con la hoja).
        public var caution: String?

        public var text: String {
            String(format: "%@ en (%.1f, %.1f, %.1f), radio %.0f mm: ", id, center.x, center.y, center.z, radius)
                + String(format: deviation > 0 ? "la malla sobresale %.1f mm de lo que midió el sensor" : "el sensor ve superficie %.1f mm por fuera de la malla",
                         abs(deviation))
                + " · \(photos) fotos" + (caution.map { " · DUDOSA, \($0)" } ?? "")
        }
    }

    public struct Check: Sendable {
        public var photos: Int
        /// Mediana de |diferencia| (mm) y fracción de la superficie medida a ≤ 1 mm y a ≤ 2 mm.
        public var medianDifference: Double
        public var withinOne: Double
        public var withinTwo: Double
        /// Distancia mediana del sensor a la pieza (mm): cuanto más lejos, más ruido.
        public var medianDistance: Double
        public var zones: [Zone]
        /// Diferencia por vértice de la malla que se imprime (mm; 0 donde no hay medida).
        public var vertexDeviation: [Double]
        /// Parte de los vértices con medida.
        public var measured: Double
    }

    private struct Cell: Hashable { var x: Int32, y: Int32, z: Int32, side: Int8 }
    private struct Hit { var triangle: Int32; var difference: Float; var view: Int32 }

    /// - Parameters:
    ///   - points: vértices en el sistema de las cámaras (mm); `stl`: los mismos en el del STL.
    static func compare(points: [SIMD3<Double>], indices: [UInt32], stl: [SIMD3<Double>], views: [DepthView], cell: Double = 6) -> Check? {
        let count = indices.count / 3
        guard count > 0, !views.isEmpty, points.count == stl.count else { return nil }
        let triangles = (0..<count).map { SIMD3(Int(indices[3 * $0]), Int(indices[3 * $0 + 1]), Int(indices[3 * $0 + 2])) }
        let normals = triangles.map { t -> SIMD3<Double> in
            let n = simd_cross(points[t.y] - points[t.x], points[t.z] - points[t.x]), l = simd_length(n)
            return l > 1e-12 ? n / l : .zero
        }

        // Cada foto: la malla vista desde su cámara (z-buffer) frente al mapa de profundidad.
        struct ViewHits { var hits: [(triangle: Int32, mesh: Double, sensor: Double, cosine: Double)] = [] }
        let storage = UnsafeMutableBufferPointer<ViewHits>.allocate(capacity: views.count)
        _ = storage.initialize(from: repeatElement(ViewHits(), count: views.count))
        defer { storage.baseAddress?.deinitialize(count: views.count); storage.deallocate() }
        nonisolated(unsafe) let out = storage
        DispatchQueue.concurrentPerform(iterations: views.count) { v in
            out[v].hits = project(views[v], points: points, triangles: triangles, normals: normals)
        }
        let perView = Array(storage)

        // El sensor trae su propia escala (y un sesgo de ~1 mm distinto en cada foto): se iguala por la mediana de la foto,
        // sin apartarse más de un 6 % de la de todo el escaneo. Aquí se compara la forma; de la escala se habla aparte.
        func median(_ v: [Double]) -> Double { let s = v.sorted(); return s.isEmpty ? .nan : s[s.count / 2] }
        let global = median(perView.flatMap { $0.hits.map { $0.mesh / $0.sensor } })
        guard global.isFinite, global > 0 else { return nil }
        var hits: [Hit] = [], distances: [Double] = [], used = 0
        for (v, view) in perView.enumerated() where view.hits.count >= 50 {
            let own = median(view.hits.map { $0.mesh / $0.sensor })
            let ratio = min(max(own, global * 0.94), global * 1.06)
            used += 1
            distances.append(median(view.hits.map(\.mesh)))
            for h in view.hits {
                // + = el sensor ve la superficie más lejos: la malla sobresale.
                let difference = (h.sensor * ratio - h.mesh) * h.cosine
                guard abs(difference) < 15 else { continue }
                hits.append(Hit(triangle: h.triangle, difference: Float(difference), view: Int32(v)))
            }
        }
        guard used >= 3, hits.count >= 500 else { return nil }

        // Promedio por celdas de superficie (posición y hacia dónde mira: las dos caras de una pared no se mezclan).
        func key(_ t: Int) -> Cell {
            let f = triangles[t], c = (points[f.x] + points[f.y] + points[f.z]) / 3 / cell, n = normals[t], a = simd_abs(n)
            let axis = a.x >= a.y && a.x >= a.z ? 0 : a.y >= a.z ? 1 : 2
            return Cell(x: Int32(c.x.rounded(.down)), y: Int32(c.y.rounded(.down)), z: Int32(c.z.rounded(.down)),
                        side: Int8(axis * 2 + (n[axis] > 0 ? 1 : 0)))
        }
        let keys = (0..<count).map(key)
        struct Bin { var even: [Double] = [], odd: [Double] = [], views = Set<Int32>(), stl = SIMD3<Double>(), at = SIMD3<Double>(), toCamera = SIMD3<Double>() }
        var bins: [Cell: Bin] = [:]
        for h in hits {
            let t = Int(h.triangle), f = triangles[t]
            var b = bins[keys[t]] ?? Bin()
            if h.view % 2 == 0 { b.even.append(Double(h.difference)) } else { b.odd.append(Double(h.difference)) }
            b.views.insert(h.view)
            b.stl += (stl[f.x] + stl[f.y] + stl[f.z]) / 3
            let p = (points[f.x] + points[f.y] + points[f.z]) / 3
            b.at += p
            b.toCamera += simd_normalize(views[Int(h.view)].camera.center - p)
            bins[keys[t]] = b
        }
        struct Surface { var value: Double, repeated: Bool, views: Set<Int32>, stl: SIMD3<Double>, at: SIMD3<Double>, out: SIMD3<Double>, weight: Int }
        let needed = max(4, min(8, used / 6))
        var surface: [Cell: Surface] = [:]
        for (k, b) in bins {
            let n = b.even.count + b.odd.count
            guard b.views.count >= needed, n >= 12 else { continue }
            let value = median(b.even + b.odd), e = median(b.even), o = median(b.odd)
            // Dos mitades independientes de las fotos tienen que decir lo mismo.
            let repeated = b.even.count >= 5 && b.odd.count >= 5 && e * o > 0 && min(abs(e), abs(o)) >= 0.6 * zoneThreshold
            surface[k] = Surface(value: value, repeated: repeated, views: b.views, stl: b.stl / Double(n), at: b.at / Double(n),
                                 out: simd_normalize(b.toCamera), weight: n)
        }
        guard surface.count >= 10 else { return nil }

        let values = surface.values.map { abs($0.value) }
        let flagged = surface.filter { $0.value.repeated && abs($0.value.value) >= zoneThreshold }
        var vertexDeviation = [Double](repeating: 0, count: stl.count), weight = [Int](repeating: 0, count: stl.count)
        for t in 0..<count {
            guard let s = surface[keys[t]] else { continue }
            for i in [triangles[t].x, triangles[t].y, triangles[t].z] { vertexDeviation[i] += s.value; weight[i] += 1 }
        }
        for i in stl.indices where weight[i] > 0 { vertexDeviation[i] /= Double(weight[i]) }
        return Check(photos: used, medianDifference: median(values),
                     withinOne: Double(values.filter { $0 <= 1 }.count) / Double(values.count),
                     withinTwo: Double(values.filter { $0 <= 2 }.count) / Double(values.count),
                     medianDistance: median(distances),
                     zones: cluster(flagged.map { ($0.key, $0.value.value, $0.value.views, $0.value.stl, $0.value.at, $0.value.out, $0.value.weight) },
                                    points: points),
                     vertexDeviation: vertexDeviation, measured: Double(weight.filter { $0 > 0 }.count) / Double(max(1, stl.count)))
    }

    /// Celdas vecinas del mismo signo, juntas; de mayor a menor.
    private static func cluster(_ cells: [(key: Cell, value: Double, views: Set<Int32>, stl: SIMD3<Double>, at: SIMD3<Double>, out: SIMD3<Double>, weight: Int)],
                                points: [SIMD3<Double>]) -> [Zone] {
        var left = Array(cells.indices), zones: [Zone] = []
        while let first = left.popLast() {
            var group = [first], frontier = [first]
            while let i = frontier.popLast() {
                let near = left.filter { j in
                    let a = cells[i].key, b = cells[j].key
                    return abs(a.x - b.x) <= 1 && abs(a.y - b.y) <= 1 && abs(a.z - b.z) <= 1 && cells[i].value * cells[j].value > 0
                }
                left.removeAll(where: near.contains)
                group += near; frontier += near
            }
            let total = Double(group.map { cells[$0].weight }.reduce(0, +))
            func mean(_ f: (Int) -> SIMD3<Double>) -> SIMD3<Double> { group.map { f($0) * Double(cells[$0].weight) }.reduce(.zero, +) / total }
            let center = mean { cells[$0].stl }, at = mean { cells[$0].at }, outward = simd_normalize(mean { cells[$0].out })
            let deviation = group.map { cells[$0].value * Double(cells[$0].weight) }.reduce(0, +) / total
            // Una celda suelta en el límite es ruido.
            if group.count == 1, abs(deviation) < 1.25 * zoneThreshold { continue }
            var caution: String?
            if center.z < baseBand {
                caution = deviation > 0 ? "junto a la hoja: puede ser papel pegado al pie de la pieza, o el sensor que lo mezcla"
                    : "junto a la hoja el sensor mezcla la pieza con el papel"
            } else if deviation < 0 {
                // Rincón: la pieza sube alrededor de la zona hacia la cámara. El sensor lo ve redondeado, por fuera.
                let around = points.lazy.filter { simd_distance($0, at) < 18 }.map { simd_dot($0 - at, outward) }.sorted()
                if around.count > 20, around[around.count * 9 / 10] > 4 { caution = "rincón o hundimiento: el sensor redondea las esquinas hacia dentro" }
            }
            zones.append(Zone(id: "", center: center, radius: max(3, group.map { simd_distance(cells[$0].stl, center) }.max() ?? 3),
                              deviation: deviation, photos: group.reduce(into: Set<Int32>()) { $0.formUnion(cells[$1].views) }.count, caution: caution))
        }
        zones.sort { ($0.caution == nil ? 1 : 0, abs($0.deviation) * $0.radius) > ($1.caution == nil ? 1 : 0, abs($1.deviation) * $1.radius) }
        return zones.prefix(12).enumerated().map { i, z in var z = z; z.id = "R\(i + 1)"; return z }
    }

    /// Lo que ve cada píxel (uno de cada dos) de la malla y del sensor, lejos de los bordes y sin mirar de refilón.
    private static func project(_ view: DepthView, points: [SIMD3<Double>], triangles: [SIMD3<Int>],
                                normals: [SIMD3<Double>]) -> [(triangle: Int32, mesh: Double, sensor: Double, cosine: Double)] {
        let camera = view.camera, step = max(1, view.width / 240)
        let w = view.width / step, h = view.height / step
        guard w > 10, h > 10 else { return [] }
        let sx = Double(w) / camera.width, sy = Double(h) / camera.height, back = camera.rotation.transpose
        let front = camera.convention == .openGL ? -1.0 : 1.0
        let projected = points.map { p -> SIMD3<Double> in
            let z = (back * (p - camera.center)).z * front
            guard z > 10, let q = camera.pixel(p) else { return SIMD3(0, 0, -1) }
            return SIMD3(q.x * sx, q.y * sy, z)
        }
        var depth = [Float](repeating: .infinity, count: w * h), owner = [Int32](repeating: -1, count: w * h)
        for (t, f) in triangles.enumerated() {
            let a = projected[f.x], b = projected[f.y], c = projected[f.z]
            guard a.z > 0, b.z > 0, c.z > 0 else { continue }
            let x0 = max(0, Int(min(a.x, b.x, c.x))), x1 = min(w - 1, Int(max(a.x, b.x, c.x)) + 1)
            let y0 = max(0, Int(min(a.y, b.y, c.y))), y1 = min(h - 1, Int(max(a.y, b.y, c.y)) + 1)
            guard x0 <= x1, y0 <= y1 else { continue }
            let area = (b.x - a.x) * (c.y - a.y) - (c.x - a.x) * (b.y - a.y)
            guard abs(area) > 1e-9 else { continue }
            for y in y0...y1 {
                for x in x0...x1 {
                    let px = Double(x) + 0.5, py = Double(y) + 0.5
                    let u = ((px - a.x) * (c.y - a.y) - (c.x - a.x) * (py - a.y)) / area
                    let v = ((b.x - a.x) * (py - a.y) - (px - a.x) * (b.y - a.y)) / area
                    guard u >= 0, v >= 0, u + v <= 1 else { continue }
                    let z = Float(1 / ((1 - u - v) / a.z + u / b.z + v / c.z)), i = y * w + x
                    if z < depth[i] { depth[i] = z; owner[i] = Int32(t) }
                }
            }
        }
        var out: [(triangle: Int32, mesh: Double, sensor: Double, cosine: Double)] = []
        let border = 4
        for y in border..<(h - border) {
            for x in border..<(w - border) {
                let i = y * w + x
                guard owner[i] >= 0 else { continue }
                let z = depth[i]
                // Cerca de un borde el sensor mezcla la pieza con lo de detrás.
                guard [i - border, i + border, i - border * w, i + border * w].allSatisfy({ abs(depth[$0] - z) < 12 }) else { continue }
                let s = view.values[(y * step + step / 2) * view.width + x * step + step / 2]
                guard s.isFinite, s > 0.05, s < 3 else { continue }
                let f = triangles[Int(owner[i])], p = (points[f.x] + points[f.y] + points[f.z]) / 3
                let cosine = abs(simd_dot(normals[Int(owner[i])], simd_normalize(p - camera.center)))
                guard cosine > 0.5 else { continue }
                out.append((owner[i], Double(z), Double(s) * 1000, cosine))
            }
        }
        return out
    }

    // MARK: - Del escaneo

    /// `nil` si ninguna foto con pose trae profundidad en metros o no hay bastantes medidas sobre la pieza.
    public static func check(folder: SessionFolder, context: Diagnostics.Context) throws -> Check? {
        let manifest = try folder.readManifest()
        let shots = Dictionary(manifest.activeShots.filter { manifest.hasMetricDepth($0) }.map { ($0.index, $0) }, uniquingKeysWith: { a, _ in a })
        guard !shots.isEmpty else { return nil }
        let trueDepth = shots.values.contains { $0.depthSource == .truedepth }
            ? DepthEncodingCheck.trueDepthEncoding(folder: folder, manifest: manifest).encoding : .meters
        let views = context.cameras.compactMap { camera -> DepthView? in
            guard let shot = shots[camera.shotIndex], let file = shot.depthFile, let url = try? folder.resolve(file),
                  let (values, w, h) = try? AuxiliaryImageIO.readDepthMeters(
                    from: url, encoding: DepthEncodingCheck.encoding(of: shot, trueDepth: trueDepth)) else { return nil }
            return DepthView(camera: camera, values: values, width: w, height: h)
        }
        let printed = try PartFidelity.printed(folder: folder, context: context)
        return compare(points: printed.inCameras, indices: printed.mesh.indices, stl: printed.mesh.positions.map { SIMD3<Double>($0) }, views: views)
    }

    /// El informe para el asistente y para Claude.
    public static func report(_ check: Check, manifest: SessionManifest) -> String {
        let sources = manifest.depthSourcesUsed.filter(\.isMetric).map(\.displayName).joined(separator: " y ")
        var lines = [String(format: "Comparado con la profundidad de %d fotos (%@), a %.0f mm de la pieza de mediana; medido el %.0f %% de los vértices.",
                            check.photos, sources, check.medianDistance, check.measured * 100)]
        lines.append(String(format: "Diferencia típica %.2f mm · el %.0f %% de la superficie medida coincide a ≤ 1 mm y el %.0f %% a ≤ 2 mm.",
                            check.medianDifference, check.withinOne * 100, check.withinTwo * 100))
        lines.append("ERROR DEL SENSOR: 0,5–0,7 mm aun promediando todas las fotos. Las fotos (compare_with_photos) son más precisas: esto solo sirve para CONFIRMAR O DESCARTAR errores de varios mm, nunca para mover la superficie hasta los puntos ni para afinar medidas.")
        let solid = check.zones.filter { $0.caution == nil }, doubtful = check.zones.filter { $0.caution != nil }
        lines.append(solid.isEmpty ? String(format: "Ninguna zona fiable discrepa %.0f mm o más: el sensor confirma la forma de la malla.", zoneThreshold)
            : "Zonas donde las dos mitades de las fotos coinciden en que la malla está mal o el sensor se equivoca:\n" + solid.map(\.text).joined(separator: "\n")
                + "\nAntes de retocar, mira cada una en las fotos (get_part_photos) y en la malla (render_region): retoca solo si las fotos lo confirman.")
        if !doubtful.isEmpty { lines.append("Discrepancias donde el sensor suele fallar (no las uses sin confirmarlas en las fotos):\n" + doubtful.map(\.text).joined(separator: "\n")) }
        if let own = manifest.scaleFactor(.lidar), manifest.effectiveScale.source != .lidar, manifest.effectiveScale.factor > 0 {
            lines.append(String(format: "Escala: la profundidad daría la pieza un %+.1f %% respecto a la escala vigente (%@). Para la forma ya se ha igualado.",
                                (own / manifest.effectiveScale.factor - 1) * 100, manifest.effectiveScale.source.rawValue))
        }
        return lines.joined(separator: "\n")
    }
}
