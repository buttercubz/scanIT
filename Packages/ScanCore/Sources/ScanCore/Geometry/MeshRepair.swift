import Foundation
import simd

/// Reparación determinista de una malla para imprimirla: soldar, limpiar, quitar piezas sueltas, orientar y tapar
/// huecos pequeños. Sin UI: el Mac la llama en segundo plano y pinta el informe.
///
/// Las tolerancias van en las unidades de la malla (en el flujo normal, mm con Z arriba, ya escalada). El orden importa:
/// soldar primero evita que las costuras de UV parezcan huecos; limpiar antes de orientar evita que un triángulo repetido
/// rompa la propagación; y los huecos se tapan al final, con la orientación ya coherente, para que el parche herede el
/// sentido de la superficie que lo rodea.
public enum MeshRepair {
    public struct Options: Codable, Sendable, Equatable {
        /// Distancia para coser grietas: se funden los vértices de borde que estén más cerca que esto.
        /// `nil` → `relativeWeldTolerance` × diagonal de la caja.
        ///
        /// El resto de vértices solo se suelda si coincide (1e-5 de la diagonal, como `MeshAnalyzer`: costuras de UV,
        /// STL sin indexar). Soldar el interior con la tolerancia grande aplastaría las zonas con aristas más cortas
        /// que ella (polos, detalles finos) en pliegues y aristas no-manifold.
        public var weldTolerance: Double?
        /// Fracción de la diagonal de la caja que se usa si no hay `weldTolerance` (1e-4: 0,017 mm en una pieza de 10 cm).
        public var relativeWeldTolerance: Double
        public var removeFloaters: Bool
        /// Pieza suelta si su área es menor que esta fracción de la principal (mismo 2 % que `MeshAnalyzer`)…
        public var floaterAreaRatio: Double
        /// …o si tiene menos triángulos que esta fracción de la principal (láminas grandes y pobres: suelo, ruido).
        public var floaterTriangleRatio: Double
        /// Giro coherente entre vecinos y hacia fuera (volumen positivo); sin esto los huecos se tapan con el giro que haya.
        public var fixOrientation: Bool
        public var fillHoles: Bool
        /// Perímetro máximo de un hueco para taparlo. Uno mayor suele ser falta de cobertura: no se inventa.
        public var maxHolePerimeter: Double

        public init(weldTolerance: Double? = nil, relativeWeldTolerance: Double = 1e-4, removeFloaters: Bool = true,
                    floaterAreaRatio: Double = 0.02, floaterTriangleRatio: Double = 0.002, fixOrientation: Bool = true,
                    fillHoles: Bool = true, maxHolePerimeter: Double = 30) {
            self.weldTolerance = weldTolerance
            self.relativeWeldTolerance = relativeWeldTolerance
            self.removeFloaters = removeFloaters
            self.floaterAreaRatio = floaterAreaRatio
            self.floaterTriangleRatio = floaterTriangleRatio
            self.fixOrientation = fixOrientation
            self.fillHoles = fillHoles
            self.maxHolePerimeter = maxHolePerimeter
        }
    }

    /// Componente conexa eliminada por pequeña.
    public struct RemovedComponent: Codable, Sendable, Equatable {
        public var triangleCount: Int
        public var area: Double
        public var centroid: Vector3
        public var boundsMin: Vector3
        public var boundsMax: Vector3
    }

    /// Hueco tapado. Su parche es geometría inventada: el visor debería resaltarlo.
    public struct FilledHole: Codable, Sendable, Equatable {
        public enum Method: String, Codable, Sendable {
            /// Recorte de orejas sobre el bucle proyectado en su plano medio.
            case earClipping
            /// Abanico desde un vértice nuevo en el centroide: el bucle proyectado se cruzaba o no tenía orejas.
            case centroidFan
        }

        public var edgeCount: Int
        public var perimeter: Double
        /// Área del parche (suma de sus triángulos, en 3D).
        public var area: Double
        public var centroid: Vector3
        /// Triángulos del parche en la malla reparada.
        public var triangles: Range<Int>
        public var method: Method
    }

    public struct Report: Codable, Sendable, Equatable {
        public var inputVertexCount: Int
        public var inputTriangleCount: Int
        /// Tolerancia usada de verdad para coser bordes (unidades de la malla).
        public var weldTolerance: Double
        /// Vértices que se fundieron con otro (costuras, duplicados, grietas cosidas).
        public var weldedVertices: Int
        /// Triángulos con índices fuera de rango o vértices no finitos.
        public var invalidTrianglesRemoved: Int
        /// Vértices repetidos tras soldar y astillas de área nula.
        public var degenerateTrianglesRemoved: Int
        /// Triángulos vecinos partidos para absorber una astilla sin abrir un hueco.
        public var trianglesSplitForSlivers: Int
        public var duplicateTrianglesRemoved: Int
        /// De mayor a menor área.
        public var removedFloaters: [RemovedComponent]
        /// Triángulos cuyo giro final difiere del que traían (tras limpiar).
        public var flippedTriangles: Int
        /// Aristas en las que no cabe una orientación coherente (superficie no orientable o cruce de capas).
        public var orientationConflicts: Int
        public var filledHoles: [FilledHole]
        /// Volumen de la entrada (soldada) si ya era cerrada; si no, `nil`.
        public var volumeBefore: Double?
        /// Análisis de la malla reparada: huecos que quedan, componentes, estanqueidad y volumen.
        public var after: MeshAnalysis
        /// Triángulos inventados (todos los parches): van al final de la malla.
        public var patchTriangles: Range<Int>

        public var floaterTrianglesRemoved: Int { removedFloaters.reduce(0) { $0 + $1.triangleCount } }
        public var floaterAreaRemoved: Double { removedFloaters.reduce(0) { $0 + $1.area } }
        public var filledArea: Double { filledHoles.reduce(0) { $0 + $1.area } }
        /// Huecos que siguen abiertos (más grandes que el límite o imposibles de triangular), con perímetro y centro.
        public var holesLeft: [MeshAnalysis.Hole] { after.holes }
        public var isWatertight: Bool { after.isWatertight }
        public var volumeAfter: Double? { after.volume }
        /// ¿Hizo algo la reparación, aparte de reindexar?
        public var changedGeometry: Bool {
            weldedVertices > 0 || invalidTrianglesRemoved > 0 || degenerateTrianglesRemoved > 0 || duplicateTrianglesRemoved > 0
                || !removedFloaters.isEmpty || flippedTriangles > 0 || !filledHoles.isEmpty
        }
    }

    public struct Result: Sendable {
        public var mesh: TriangleMesh
        public var report: Report

        /// `true` si el triángulo `t` de `mesh` es un parche inventado.
        public func isPatch(_ triangle: Int) -> Bool { report.patchTriangles.contains(triangle) }
        /// Un valor por triángulo, para colorear los parches en el visor.
        public var patchMask: [Bool] { (0..<mesh.triangleCount).map { report.patchTriangles.contains($0) } }
    }

    // MARK: - Reparación

    /// Repara `input` y devuelve la malla nueva con su informe. Determinista: misma entrada → misma salida.
    /// Los triángulos conservan su orden relativo; los parches de los huecos se añaden al final (`patchTriangles`).
    public static func repair(_ input: TriangleMesh, options: Options = Options()) -> Result {
        // 1. Entrada saneada: la rejilla de soldadura convierte coordenadas a entero y un NaN la haría saltar.
        //    Los vértices que quedan conservan su orden: una malla ya limpia sale idéntica.
        let vertexTotal = input.positions.count
        let finite = input.positions.map { $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }
        var compactIndex = [Int32](repeating: -1, count: vertexTotal)
        var valid: [Int] = []
        valid.reserveCapacity(input.indices.count / 3)
        var invalid = 0
        for t in 0..<(input.indices.count / 3) {
            let i0 = Int(input.indices[3 * t]), i1 = Int(input.indices[3 * t + 1]), i2 = Int(input.indices[3 * t + 2])
            guard i0 < vertexTotal, i1 < vertexTotal, i2 < vertexTotal, finite[i0], finite[i1], finite[i2] else {
                invalid += 1
                continue
            }
            valid.append(t)
            compactIndex[i0] = 0
            compactIndex[i1] = 0
            compactIndex[i2] = 0
        }
        var rawPositions: [SIMD3<Float>] = []
        for v in 0..<vertexTotal where compactIndex[v] >= 0 {
            compactIndex[v] = Int32(rawPositions.count)
            rawPositions.append(input.positions[v])
        }
        var flat: [UInt32] = []
        flat.reserveCapacity(valid.count * 3)
        for t in valid { for k in 0..<3 { flat.append(UInt32(compactIndex[Int(input.indices[3 * t + k])])) } }

        // 2. Soldar: todo lo que coincide y, con la tolerancia grande, solo los bordes (grietas). Por debajo de ~1e-9 de
        //    la coordenada mayor ni Float distingue ni la rejilla cabe en Int64.
        var lo = SIMD3<Float>(repeating: .greatestFiniteMagnitude), hi = -lo
        for p in rawPositions { lo = simd_min(lo, p); hi = simd_max(hi, p) }
        let diagonal = rawPositions.isEmpty ? 0 : Double(simd_length(hi - lo))
        let maxAbs = rawPositions.isEmpty ? 0 : Double(max(simd_reduce_max(simd_abs(lo)), simd_reduce_max(simd_abs(hi))))
        let floor = max(maxAbs * 1e-9, 1e-12)
        let requested = options.weldTolerance ?? diagonal * options.relativeWeldTolerance
        let tolerance = max(requested.isFinite ? requested : 0, floor)
        let seamTolerance = min(max(diagonal * 1e-5, floor), tolerance)
        var welded = MeshAnalyzer.welded(TriangleMesh(positions: rawPositions, indices: flat), tolerance: seamTolerance)
        if tolerance > seamTolerance { welded = weldingBoundaries(welded, tolerance: tolerance) }
        var positions = welded.positions
        var pd = positions.map { SIMD3<Double>($0) }
        let weldedVertices = rawPositions.count - positions.count

        // 3. Triángulos con un vértice repetido (agujas que la soldadura cerró): no tienen área ni aristas útiles.
        var tris: [SIMD3<UInt32>] = []
        tris.reserveCapacity(welded.indices.count / 3)
        var degenerate = 0
        for t in 0..<welded.triangleCount {
            let tri = SIMD3(welded.indices[3 * t], welded.indices[3 * t + 1], welded.indices[3 * t + 2])
            if tri.x == tri.y || tri.y == tri.z || tri.x == tri.z { degenerate += 1 } else { tris.append(tri) }
        }
        let volumeBefore = closedVolume(tris, pd)

        // 4. Duplicados exactos (mismos tres vértices, con cualquier giro): se queda el primero.
        var duplicates = 0
        tris = removingDuplicates(tris, removed: &duplicates)

        // 5. Astillas: área nula con tres vértices distintos. Quitarlas sin más abriría una rendija; se parte el
        //    vecino de la arista larga por el vértice que cae sobre ella y la astilla sobra. Con la tolerancia de
        //    costura, no la de grietas: las agujas legítimas de un abanico denso (polos) no son astillas.
        var splits = 0
        tris = resolvingSlivers(tris, pd, tolerance: seamTolerance, removed: &degenerate, split: &splits)
        tris = removingDuplicates(tris, removed: &duplicates)

        // 6. Piezas sueltas.
        var removedFloaters: [RemovedComponent] = []
        if options.removeFloaters {
            tris = removingFloaters(tris, pd, vertexCount: positions.count, options: options, removed: &removedFloaters)
        }

        // 7. Orientación coherente y hacia fuera.
        var flipped = 0, conflicts = 0
        if options.fixOrientation {
            tris = orienting(tris, pd, vertexCount: positions.count, flipped: &flipped, conflicts: &conflicts)
        }

        // 8. Huecos.
        let firstPatch = tris.count
        var filled: [FilledHole] = []
        if options.fillHoles {
            let loops = boundaryLoops(HalfEdgeIndex(tris, vertexCount: positions.count))
            for loop in loops {
                let pts = loop.map { pd[Int($0)] }
                var perimeter = 0.0
                for i in pts.indices { perimeter += simd_distance(pts[i], pts[(i + 1) % pts.count]) }
                guard perimeter <= options.maxHolePerimeter else { continue }
                let (local, method) = triangulateLoop(pts)
                guard !local.isEmpty else { continue }
                let centroid = pts.reduce(.zero, +) / Double(pts.count)
                var extra: UInt32 = 0
                if method == .centroidFan {
                    extra = UInt32(positions.count)
                    positions.append(SIMD3<Float>(centroid))
                    pd.append(centroid)
                }
                let start = tris.count
                var area = 0.0
                func global(_ i: Int) -> UInt32 { i == loop.count ? extra : loop[i] }
                for l in local {
                    let tri = SIMD3(global(l.x), global(l.y), global(l.z))
                    tris.append(tri)
                    area += simd_length(simd_cross(pd[Int(tri.y)] - pd[Int(tri.x)], pd[Int(tri.z)] - pd[Int(tri.x)])) / 2
                }
                filled.append(FilledHole(edgeCount: loop.count, perimeter: perimeter, area: area, centroid: vector(centroid),
                                         triangles: start..<tris.count, method: method))
            }
        }

        // 9. Sin vértices huérfanos (los de las piezas quitadas); se conserva el orden de los que quedan.
        var remap = [Int32](repeating: -1, count: positions.count)
        for tri in tris { for k in 0..<3 { remap[Int(tri[k])] = 0 } }
        var outPositions: [SIMD3<Float>] = []
        for v in positions.indices where remap[v] >= 0 {
            remap[v] = Int32(outPositions.count)
            outPositions.append(positions[v])
        }
        var outIndices: [UInt32] = []
        outIndices.reserveCapacity(tris.count * 3)
        for tri in tris { for k in 0..<3 { outIndices.append(UInt32(remap[Int(tri[k])])) } }
        let mesh = TriangleMesh(positions: outPositions, indices: outIndices)

        let report = Report(
            inputVertexCount: vertexTotal,
            inputTriangleCount: input.indices.count / 3,
            weldTolerance: tolerance,
            weldedVertices: weldedVertices,
            invalidTrianglesRemoved: invalid,
            degenerateTrianglesRemoved: degenerate,
            trianglesSplitForSlivers: splits,
            duplicateTrianglesRemoved: duplicates,
            removedFloaters: removedFloaters,
            flippedTriangles: flipped,
            orientationConflicts: conflicts,
            filledHoles: filled,
            volumeBefore: volumeBefore,
            after: MeshAnalyzer.analyze(mesh),
            patchTriangles: firstPatch..<tris.count
        )
        return Result(mesh: mesh, report: report)
    }

    // MARK: - Pasos

    /// Funde los vértices de borde que estén a menos de `tolerance` entre sí (cose grietas entre trozos) y quita los que
    /// sobran, conservando el orden. Los interiores no se tocan.
    static func weldingBoundaries(_ mesh: TriangleMesh, tolerance: Double) -> TriangleMesh {
        let vertexCount = mesh.positions.count
        var tris: [SIMD3<UInt32>] = []
        tris.reserveCapacity(mesh.triangleCount)
        for t in 0..<mesh.triangleCount {
            let tri = SIMD3(mesh.indices[3 * t], mesh.indices[3 * t + 1], mesh.indices[3 * t + 2])
            if tri.x != tri.y, tri.y != tri.z, tri.x != tri.z { tris.append(tri) }
        }
        let index = HalfEdgeIndex(tris, vertexCount: vertexCount)
        var boundary = [Bool](repeating: false, count: vertexCount)
        for h in 0..<(tris.count * 3) where index.mates(h).count == 1 {
            boundary[Int(index.origin(h))] = true
            boundary[Int(index.target(h))] = true
        }
        var remap = (0..<vertexCount).map { UInt32($0) }
        var cells: [SIMD3<Int64>: [UInt32]] = [:]
        var merged = false
        for v in 0..<vertexCount where boundary[v] {
            let p = mesh.positions[v]
            let cell = SIMD3<Int64>((SIMD3<Double>(p) / tolerance).rounded(.down))
            var found: UInt32?
            search: for dx in -1...1 { for dy in -1...1 { for dz in -1...1 {
                for j in cells[cell &+ SIMD3(Int64(dx), Int64(dy), Int64(dz))] ?? []
                where Double(simd_distance(mesh.positions[Int(j)], p)) <= tolerance {
                    found = j
                    break search
                }
            } } }
            if let found {
                remap[v] = found
                merged = true
            } else {
                cells[cell, default: []].append(UInt32(v))
            }
        }
        guard merged else { return mesh }
        var newIndex = [UInt32](repeating: 0, count: vertexCount)
        var positions: [SIMD3<Float>] = []
        for v in 0..<vertexCount where remap[v] == UInt32(v) {
            newIndex[v] = UInt32(positions.count)
            positions.append(mesh.positions[v])
        }
        return TriangleMesh(positions: positions, indices: mesh.indices.map { newIndex[Int(remap[Int($0)])] })
    }

    /// Volumen si la malla es cerrada (cada arista con exactamente dos triángulos), con el mismo criterio que `MeshAnalyzer`.
    static func closedVolume(_ tris: [SIMD3<UInt32>], _ p: [SIMD3<Double>]) -> Double? {
        guard !tris.isEmpty else { return nil }
        let index = HalfEdgeIndex(tris, vertexCount: p.count)
        for h in 0..<(tris.count * 3) where index.mates(h).count != 2 { return nil }
        let ref = p[Int(tris[0].x)]
        var volume = 0.0
        for t in tris { volume += signedVolume(p[Int(t.x)] - ref, p[Int(t.y)] - ref, p[Int(t.z)] - ref) }
        return abs(volume)
    }

    static func removingDuplicates(_ tris: [SIMD3<UInt32>], removed: inout Int) -> [SIMD3<UInt32>] {
        var seen = Set<SIMD3<UInt32>>(minimumCapacity: tris.count)
        var out: [SIMD3<UInt32>] = []
        out.reserveCapacity(tris.count)
        for t in tris {
            let a = min(t.x, t.y, t.z), c = max(t.x, t.y, t.z)
            let b = t.x ^ t.y ^ t.z ^ a ^ c
            if seen.insert(SIMD3(a, b, c)).inserted { out.append(t) } else { removed += 1 }
        }
        return out
    }

    /// Si `tri` es una astilla (su vértice opuesto a la arista más larga queda a menos de `tolerance` de ella),
    /// devuelve esa arista `a→c` en el sentido del triángulo y el vértice `b` que cae encima.
    static func sliver(_ tri: SIMD3<UInt32>, _ p: [SIMD3<Double>], tolerance: Double) -> (a: UInt32, b: UInt32, c: UInt32)? {
        var best = -1, bestLength = 0.0
        for k in 0..<3 {
            let l = simd_distance_squared(p[Int(tri[k])], p[Int(tri[(k + 1) % 3])])
            if l > bestLength { bestLength = l; best = k }
        }
        guard best >= 0 else { return nil }
        let a = tri[best], c = tri[(best + 1) % 3], b = tri[(best + 2) % 3]
        let pa = p[Int(a)]
        let height = simd_length(simd_cross(p[Int(c)] - pa, p[Int(b)] - pa)) / bestLength.squareRoot()
        return height <= tolerance ? (a, b, c) : nil
    }

    static func resolvingSlivers(_ input: [SIMD3<UInt32>], _ p: [SIMD3<Double>], tolerance: Double,
                                 removed: inout Int, split: inout Int) -> [SIMD3<UInt32>] {
        var queue = input.indices.filter { sliver(input[$0], p, tolerance: tolerance) != nil }
        guard !queue.isEmpty else { return input }
        var tris = input
        var alive = [Bool](repeating: true, count: tris.count)
        // Solo hace falta el mapa de aristas si hay astillas (raro en mallas de fotogrametría).
        var byEdge: [UInt64: [Int]] = [:]
        func link(_ t: Int) { for k in 0..<3 { byEdge[MeshAnalyzer.key(tris[t][k], tris[t][(k + 1) % 3]), default: []].append(t) } }
        func unlink(_ t: Int) {
            for k in 0..<3 { byEdge[MeshAnalyzer.key(tris[t][k], tris[t][(k + 1) % 3])]?.removeAll { $0 == t } }
        }
        for t in tris.indices { link(t) }

        // Una cadena de astillas puede generar otras al partir; el tope evita bucles con geometría patológica.
        var budget = 4 * queue.count + 1000
        var cursor = 0
        while cursor < queue.count, budget > 0 {
            let t = queue[cursor]
            cursor += 1
            budget -= 1
            guard alive[t], let s = sliver(tris[t], p, tolerance: tolerance) else { continue }
            let (a, b, c) = s
            let neighbours = (byEdge[MeshAnalyzer.key(a, c)] ?? []).filter { $0 != t && alive[$0] }
            unlink(t)
            alive[t] = false
            removed += 1
            for nb in neighbours {
                let tri = tris[nb]
                // Gira el vecino para que empiece por la arista compartida: (u, v, x) con {u, v} = {a, c}.
                guard let k = (0..<3).first(where: { tri[$0] != a && tri[$0] != c }) else { continue }
                let x = tri[k], u = tri[(k + 1) % 3], v = tri[(k + 2) % 3]
                unlink(nb)
                if x == b { // la misma astilla con otro giro: sobra igual
                    alive[nb] = false
                    removed += 1
                    continue
                }
                tris[nb] = SIMD3(u, b, x)
                tris.append(SIMD3(b, v, x))
                alive.append(true)
                link(nb)
                link(tris.count - 1)
                split += 1
                for s in [nb, tris.count - 1] where sliver(tris[s], p, tolerance: tolerance) != nil { queue.append(s) }
            }
        }
        return tris.indices.filter { alive[$0] }.map { tris[$0] }
    }

    static func removingFloaters(_ tris: [SIMD3<UInt32>], _ p: [SIMD3<Double>], vertexCount: Int, options: Options,
                                 removed: inout [RemovedComponent]) -> [SIMD3<UInt32>] {
        guard !tris.isEmpty else { return tris }
        // Conexas por vértice compartido, como en `MeshAnalyzer`.
        var parent = Array(0..<vertexCount)
        func find(_ x: Int) -> Int {
            var r = x
            while parent[r] != r { r = parent[r] }
            var y = x
            while parent[y] != r { let nx = parent[y]; parent[y] = r; y = nx }
            return r
        }
        for t in tris {
            let a = find(Int(t.x))
            parent[find(Int(t.y))] = a
            parent[find(Int(t.z))] = a
        }
        struct Acc { var count = 0; var area = 0.0; var weighted = SIMD3<Double>.zero
                     var lo = SIMD3<Double>(repeating: .infinity); var hi = SIMD3<Double>(repeating: -.infinity) }
        var roots = [Int](repeating: 0, count: tris.count)
        var acc: [Int: Acc] = [:]
        for (i, t) in tris.enumerated() {
            let r = find(Int(t.x))
            roots[i] = r
            let a = p[Int(t.x)], b = p[Int(t.y)], c = p[Int(t.z)]
            let area = simd_length(simd_cross(b - a, c - a)) / 2
            var s = acc[r] ?? Acc()
            s.count += 1
            s.area += area
            s.weighted += area * (a + b + c) / 3
            s.lo = simd_min(s.lo, simd_min(a, simd_min(b, c)))
            s.hi = simd_max(s.hi, simd_max(a, simd_max(b, c)))
            acc[r] = s
        }
        // Principal = mayor área; desempate fijo para no depender del orden de un Dictionary.
        let main = acc.max { l, r in
            (l.value.area, l.value.count, -l.key) < (r.value.area, r.value.count, -r.key)
        }!.value
        var drop = Set<Int>()
        for (root, s) in acc where s.area < options.floaterAreaRatio * main.area
            || Double(s.count) < options.floaterTriangleRatio * Double(main.count) {
            drop.insert(root)
            let centroid = s.area > 0 ? s.weighted / s.area : (s.lo + s.hi) / 2
            removed.append(RemovedComponent(triangleCount: s.count, area: s.area, centroid: vector(centroid),
                                            boundsMin: vector(s.lo), boundsMax: vector(s.hi)))
        }
        removed.sort {
            if $0.area != $1.area { return $0.area > $1.area }
            if $0.triangleCount != $1.triangleCount { return $0.triangleCount > $1.triangleCount }
            return ($0.boundsMin.x, $0.boundsMin.y, $0.boundsMin.z) < ($1.boundsMin.x, $1.boundsMin.y, $1.boundsMin.z)
        }
        guard !drop.isEmpty else { return tris }
        return tris.indices.filter { !drop.contains(roots[$0]) }.map { tris[$0] }
    }

    /// BFS por aristas manifold: cada vecino hereda el giro (una arista compartida debe recorrerse en sentidos
    /// opuestos). Luego cada componente se gira entera si su volumen con signo es negativo. En las abiertas el volumen
    /// se mide tapando virtualmente sus bordes con un abanico: así es independiente del origen y sirve igual para una
    /// pieza a la que le falta la base (lo normal al escanear apoyada).
    static func orienting(_ input: [SIMD3<UInt32>], _ p: [SIMD3<Double>], vertexCount: Int,
                          flipped: inout Int, conflicts: inout Int) -> [SIMD3<UInt32>] {
        let n = input.count
        guard n > 0 else { return input }
        let index = HalfEdgeIndex(input, vertexCount: vertexCount)
        var parity = [Int8](repeating: -1, count: n)
        var component = [Int32](repeating: -1, count: n)
        var componentCount: Int32 = 0
        var queue: [Int] = []
        queue.reserveCapacity(n)
        for seed in 0..<n where parity[seed] < 0 {
            parity[seed] = 0
            component[seed] = componentCount
            queue.removeAll(keepingCapacity: true)
            queue.append(seed)
            var head = 0
            while head < queue.count {
                let t = queue[head]
                head += 1
                for k in 0..<3 {
                    let h = 3 * t + k
                    let (count, other) = index.mates(h)
                    guard count == 2, other >= 0 else { continue } // borde o no-manifold: no se propaga
                    let t2 = other / 3
                    guard t2 != t else { continue }
                    let want = parity[t] ^ (index.origin(other) == index.origin(h) ? 1 : 0)
                    if parity[t2] < 0 {
                        parity[t2] = want
                        component[t2] = componentCount
                        queue.append(t2)
                    } else if parity[t2] != want, h < other {
                        conflicts += 1
                    }
                }
            }
            componentCount += 1
        }

        var tris = input
        for t in 0..<n where parity[t] == 1 { tris[t] = SIMD3(tris[t].x, tris[t].z, tris[t].y) }

        // Volumen con signo por componente (+ abanicos sobre sus bordes), respecto al centro de la caja.
        var lo = SIMD3<Double>(repeating: .infinity), hi = -lo
        for t in tris { for k in 0..<3 { lo = simd_min(lo, p[Int(t[k])]); hi = simd_max(hi, p[Int(t[k])]) } }
        let ref = (lo + hi) / 2
        var volume = [Double](repeating: 0, count: Int(componentCount))
        var vertexComponent = [Int32](repeating: -1, count: vertexCount)
        for (i, t) in tris.enumerated() {
            volume[Int(component[i])] += signedVolume(p[Int(t.x)] - ref, p[Int(t.y)] - ref, p[Int(t.z)] - ref)
            for k in 0..<3 { vertexComponent[Int(t[k])] = component[i] }
        }
        for loop in boundaryLoops(HalfEdgeIndex(tris, vertexCount: vertexCount)) {
            let c = Int(vertexComponent[Int(loop[0])])
            let pts = loop.map { p[Int($0)] - ref }
            let g = pts.reduce(.zero, +) / Double(pts.count)
            for i in pts.indices { volume[c] += signedVolume(pts[i], pts[(i + 1) % pts.count], g) }
        }
        for t in 0..<n {
            let inward = volume[Int(component[t])] < 0
            if inward { tris[t] = SIMD3(tris[t].x, tris[t].z, tris[t].y) }
            if (parity[t] == 1) != inward { flipped += 1 }
        }
        return tris
    }

    /// Bucles de borde, ya en el sentido del parche: cada semiarista de borde `u→v` aporta `v→u`, así los triángulos
    /// nuevos giran como la superficie. Un vértice que el bucle pisa dos veces (huecos que se tocan) lo parte en dos.
    static func boundaryLoops(_ index: HalfEdgeIndex) -> [[UInt32]] {
        var next: [UInt32: [UInt32]] = [:]
        for h in 0..<(index.tris.count * 3) where index.mates(h).count == 1 {
            next[index.target(h), default: []].append(index.origin(h))
        }
        var loops: [[UInt32]] = []
        for start in next.keys.sorted() {
            while next[start]?.isEmpty == false {
                var path: [UInt32] = [start]
                var position: [UInt32: Int] = [start: 0]
                var current = start
                while true {
                    // Sin salida: cadena abierta por bordes incoherentes (no-manifold); se abandona sin taparla.
                    guard var outs = next[current], !outs.isEmpty else { break }
                    let nxt = outs.removeFirst()
                    next[current] = outs
                    if let j = position[nxt] {
                        if path.count - j >= 3 { loops.append(Array(path[j...])) }
                        for v in path[(j + 1)...] { position[v] = nil }
                        path.removeSubrange((j + 1)...)
                        current = nxt
                        if path.count == 1 { break }
                    } else {
                        position[nxt] = path.count
                        path.append(nxt)
                        current = nxt
                    }
                }
            }
        }
        return loops
    }

    // MARK: - Triangulación de huecos

    /// Triangula un bucle ya orientado como el parche; los triángulos salen con su mismo giro. Devuelve índices locales
    /// al bucle; el índice `pts.count` es el centroide, que solo aparece con `.centroidFan`.
    static func triangulateLoop(_ pts: [SIMD3<Double>]) -> (triangles: [SIMD3<Int>], method: FilledHole.Method) {
        let n = pts.count
        guard n >= 3 else { return ([], .earClipping) }
        if n == 3 { return ([SIMD3(0, 1, 2)], .earClipping) }
        let fan = ((0..<n).map { SIMD3($0, ($0 + 1) % n, n) }, FilledHole.Method.centroidFan)
        let center = pts.reduce(.zero, +) / Double(n)
        // Normal de Newell: media ponderada por área, robusta en bucles no planos y alineada con su giro.
        var newell = SIMD3<Double>.zero
        var extent = 0.0
        for i in 0..<n {
            newell += simd_cross(pts[i] - center, pts[(i + 1) % n] - center)
            extent = max(extent, simd_length(pts[i] - center))
        }
        let length = simd_length(newell)
        guard length > 1e-12 * extent * extent else { return fan }
        let normal = newell / length
        let helper: SIMD3<Double> = abs(normal.x) < 0.9 ? [1, 0, 0] : [0, 1, 0]
        let e1 = simd_normalize(simd_cross(helper, normal))
        let e2 = simd_cross(normal, e1) // e1 × e2 = normal → el bucle queda antihorario en 2D
        let q = pts.map { SIMD2(simd_dot($0 - center, e1), simd_dot($0 - center, e2)) }
        let eps = 1e-12 * extent * extent
        guard !selfIntersects(q, eps: eps), let ears = earClip(q, pts, eps: eps) else { return fan }
        return (ears, .earClipping)
    }

    /// Recorte de orejas que en cada paso corta la oreja de mejor forma (en 3D). Solo un vértice no convexo puede
    /// caer dentro de una oreja candidata, así que basta con mirar esos. `nil` si se queda sin orejas.
    static func earClip(_ q: [SIMD2<Double>], _ p: [SIMD3<Double>], eps: Double) -> [SIMD3<Int>]? {
        var ring = Array(q.indices)
        var out: [SIMD3<Int>] = []
        out.reserveCapacity(q.count - 2)
        var convex: [Bool] = []
        var reflex: [Int] = []
        while ring.count > 3 {
            let m = ring.count
            convex = [Bool](repeating: false, count: m)
            reflex.removeAll(keepingCapacity: true)
            for j in 0..<m {
                let a = q[ring[(j + m - 1) % m]], b = q[ring[j]], c = q[ring[(j + 1) % m]]
                // Los colineales cuentan como no convexos: una oreja plana dejaría un triángulo de área nula.
                if cross2(b - a, c - b) > eps { convex[j] = true } else { reflex.append(ring[j]) }
            }
            var best = -1, bestQuality = -Double.infinity
            for j in 0..<m where convex[j] {
                let ia = ring[(j + m - 1) % m], ib = ring[j], ic = ring[(j + 1) % m]
                let blocked = reflex.contains { $0 != ia && $0 != ic && inTriangle(q[$0], q[ia], q[ib], q[ic], eps: eps) }
                guard !blocked else { continue }
                let quality = triangleQuality(p[ia], p[ib], p[ic])
                if quality > bestQuality { bestQuality = quality; best = j }
            }
            guard best >= 0 else { return nil }
            out.append(SIMD3(ring[(best + m - 1) % m], ring[best], ring[(best + 1) % m]))
            ring.remove(at: best)
        }
        out.append(SIMD3(ring[0], ring[1], ring[2]))
        return out
    }

    /// Cruce propio entre lados no contiguos (los contactos sin cruce los resuelve el recorte de orejas).
    static func selfIntersects(_ q: [SIMD2<Double>], eps: Double) -> Bool {
        let n = q.count
        guard n > 3 else { return false }
        for i in 0..<(n - 2) {
            let p1 = q[i], p2 = q[i + 1]
            for j in (i + 2)..<n where !(i == 0 && j == n - 1) {
                let q1 = q[j], q2 = q[(j + 1) % n]
                let d1 = cross2(q2 - q1, p1 - q1), d2 = cross2(q2 - q1, p2 - q1)
                let d3 = cross2(p2 - p1, q1 - p1), d4 = cross2(p2 - p1, q2 - p1)
                if ((d1 > eps && d2 < -eps) || (d1 < -eps && d2 > eps)) && ((d3 > eps && d4 < -eps) || (d3 < -eps && d4 > eps)) {
                    return true
                }
            }
        }
        return false
    }

    /// Dentro o sobre el borde de un triángulo antihorario.
    @inline(__always)
    static func inTriangle(_ x: SIMD2<Double>, _ a: SIMD2<Double>, _ b: SIMD2<Double>, _ c: SIMD2<Double>, eps: Double) -> Bool {
        cross2(b - a, x - a) >= -eps && cross2(c - b, x - b) >= -eps && cross2(a - c, x - c) >= -eps
    }

    /// 1 = equilátero, 0 = degenerado.
    @inline(__always)
    static func triangleQuality(_ a: SIMD3<Double>, _ b: SIMD3<Double>, _ c: SIMD3<Double>) -> Double {
        let sum = simd_distance_squared(a, b) + simd_distance_squared(b, c) + simd_distance_squared(c, a)
        guard sum > 0 else { return 0 }
        return 2 * 3.0.squareRoot() * simd_length(simd_cross(b - a, c - a)) / sum
    }

    @inline(__always) static func cross2(_ a: SIMD2<Double>, _ b: SIMD2<Double>) -> Double { a.x * b.y - a.y * b.x }

    @inline(__always) static func signedVolume(_ a: SIMD3<Double>, _ b: SIMD3<Double>, _ c: SIMD3<Double>) -> Double {
        simd_dot(a, simd_cross(b, c)) / 6
    }

    @inline(__always) static func vector(_ v: SIMD3<Double>) -> Vector3 { Vector3(x: v.x, y: v.y, z: v.z) }
}

/// Semiaristas agrupadas por vértice de origen (CSR). Con 300k triángulos sale más barato y determinista que un
/// diccionario de aristas: la gemela se busca entre las pocas salientes de cada extremo. La semiarista `h` es la
/// arista `k = h % 3` del triángulo `h / 3`.
struct HalfEdgeIndex {
    let tris: [SIMD3<UInt32>]
    private let first: [Int32]
    private let list: [Int32]

    init(_ tris: [SIMD3<UInt32>], vertexCount: Int) {
        self.tris = tris
        var first = [Int32](repeating: 0, count: vertexCount + 1)
        for t in tris { for k in 0..<3 { first[Int(t[k]) + 1] += 1 } }
        for v in 0..<vertexCount { first[v + 1] += first[v] }
        var fill = first
        var list = [Int32](repeating: 0, count: tris.count * 3)
        for (t, tri) in tris.enumerated() {
            for k in 0..<3 {
                let v = Int(tri[k])
                list[Int(fill[v])] = Int32(3 * t + k)
                fill[v] += 1
            }
        }
        self.first = first
        self.list = list
    }

    @inline(__always) func origin(_ h: Int) -> UInt32 { tris[h / 3][h % 3] }
    @inline(__always) func target(_ h: Int) -> UInt32 { tris[h / 3][(h % 3 + 1) % 3] }

    /// Semiaristas sobre la misma arista no dirigida que `h` (contando `h`) y la primera de las otras (−1 si no hay).
    func mates(_ h: Int) -> (count: Int, other: Int) {
        let u = Int(origin(h)), v = Int(target(h))
        var count = 0, other = -1
        for i in Int(first[u])..<Int(first[u + 1]) {
            let g = Int(list[i])
            if Int(target(g)) == v {
                count += 1
                if g != h, other < 0 { other = g }
            }
        }
        for i in Int(first[v])..<Int(first[v + 1]) {
            let g = Int(list[i])
            if Int(target(g)) == u {
                count += 1
                if other < 0 { other = g }
            }
        }
        return (count, other)
    }
}
