import Foundation
import simd
import ScanCore

/// Cuánto «infla» RealityKit la superficie, medido donde la verdad se conoce sin calibre: la hoja de calibración.
///
/// Los marcadores dan el plano real del papel (triangulados desde las fotos, no desde la malla). La malla reconstruida
/// suele incluir un trozo de hoja alrededor de la pieza; su altura sobre ese plano es el desplazamiento de la superficie
/// hacia fuera. Positivo = superficie inflada (todas las cotas exteriores salen más grandes y los agujeros más pequeños).
public enum SurfaceBias {
    public struct Measurement: Codable, Sendable, Equatable {
        /// Desplazamiento mediano de la superficie reconstruida hacia fuera, en mm (positivo = inflada).
        public var millimeters: Double
        /// Dispersión robusta (1,4826 · MAD), mm.
        public var spreadMillimeters: Double
        /// Área de hoja medida, mm².
        public var areaSquareMillimeters: Double
        public var triangles: Int
        /// De dónde sale: "hoja".
        public var source: String
        /// Malla y escala con que se midió (para saber si sigue valiendo).
        public var meshModified: Date?
        public var scaleFactor: Double
        public var measuredAt: Date
    }

    public struct Options: Sendable {
        /// Solo triángulos a menos de esto del plano del papel (mm).
        public var maxHeight = 2.0
        /// Ángulo máximo entre la normal del triángulo y la del papel.
        public var maxTiltDegrees = 25.0
        /// Margen alrededor de la huella de la pieza (mm): el pie de la pieza se funde con la hoja.
        public var footprintMargin = 6.0
        /// Margen junto al borde de la malla (mm): donde RealityKit corta la caja a reconstruir, el papel se deshilacha.
        public var edgeMargin = 6.0
        /// Altura sobre el papel a partir de la cual un vértice es «pieza» (mm).
        public var partHeight = 1.5
        /// Mínimo de área medida para fiarse (mm²): ~4 × 4 cm.
        public var minArea = 1500.0
        public var minTriangles = 150
        public init() {}
    }

    /// Mide sobre la malla cruda (coordenadas del modelo, antes del recorte) con la estimación de la hoja.
    public static func fromSheet(mesh: TriangleMesh, estimate: MarkerScaleEstimate, options: Options = Options()) -> Measurement? {
        let k = 1000 * estimate.factor
        guard k > 0, estimate.sheetTranslationMillimeters.count == 3, estimate.residualRMSMillimeters < 3,
              mesh.triangleCount > 0 else { return nil }
        let rotation = estimate.rotation
        let t = SIMD3(estimate.sheetTranslationMillimeters[0], estimate.sheetTranslationMillimeters[1],
                      estimate.sheetTranslationMillimeters[2])
        func toSheet(_ p: SIMD3<Float>) -> SIMD3<Double> { rotation.act(k * SIMD3<Double>(p)) + t }
        let up = simd_normalize(rotation.inverse.act(SIMD3<Double>(0, 0, 1)))

        // Huella de la pieza en planta (celdas de 2 mm), con margen.
        let cell = 2.0
        func key(_ q: SIMD3<Double>) -> SIMD2<Int32> { SIMD2(Int32((q.x / cell).rounded(.down)), Int32((q.y / cell).rounded(.down))) }
        var part = Set<SIMD2<Int32>>()
        for p in mesh.positions {
            let q = toSheet(p)
            if q.z > options.partHeight, q.z < 400 { part.insert(key(q)) }
        }
        let r = Int32((options.footprintMargin / cell).rounded(.up))
        var footprint = Set<SIMD2<Int32>>()
        footprint.reserveCapacity(part.count * Int((2 * r + 1) * (2 * r + 1)))
        for c in part {
            for dx in -r...r { for dy in -r...r where dx * dx + dy * dy <= r * r { footprint.insert(c &+ SIMD2(dx, dy)) } }
        }

        // Borde de la malla (aristas de un solo triángulo), con margen.
        var edgeCount: [UInt64: UInt8] = [:]
        for tIndex in 0..<mesh.triangleCount {
            let i = mesh.indices[3 * tIndex], j = mesh.indices[3 * tIndex + 1], l = mesh.indices[3 * tIndex + 2]
            for (a, b) in [(i, j), (j, l), (l, i)] {
                let edge = UInt64(min(a, b)) << 32 | UInt64(max(a, b))
                edgeCount[edge, default: 0] &+= 1
            }
        }
        let er = Int32((options.edgeMargin / cell).rounded(.up))
        for (edge, count) in edgeCount where count == 1 {
            let c = key(toSheet(mesh.positions[Int(edge >> 32)]))
            for dx in -er...er { for dy in -er...er where dx * dx + dy * dy <= er * er { footprint.insert(c &+ SIMD2(dx, dy)) } }
        }

        // Dentro del papel (lo común a A4 y Carta: 210 × 279 mm, con margen) y fuera de la huella.
        let halfW = 105.0 - 4, halfH = 139.7 - 4
        let minCos = cos(options.maxTiltDegrees * .pi / 180)
        var samples: [(h: Double, w: Double)] = []
        for tIndex in 0..<mesh.triangleCount {
            let (a, b, c) = mesh.triangle(tIndex)
            let cross = SIMD3<Double>(simd_cross(b - a, c - a))
            let len = simd_length(cross)
            guard len > 0 else { continue }
            // La orientación de la hoja en la malla da igual: «fuera» del papel es siempre hacia arriba.
            guard abs(simd_dot(cross / len, up)) >= minCos else { continue }
            let q = toSheet((a + b + c) / 3)
            guard abs(q.z) < options.maxHeight, abs(q.x) < halfW, abs(q.y) < halfH, !footprint.contains(key(q)) else { continue }
            samples.append((q.z, 0.5 * len * k * k))
        }
        let area = samples.reduce(0) { $0 + $1.w }
        guard samples.count >= options.minTriangles, area >= options.minArea else { return nil }
        let median = weightedMedian(samples)
        let mad = weightedMedian(samples.map { (abs($0.h - median), $0.w) })
        return Measurement(millimeters: median, spreadMillimeters: 1.4826 * mad, areaSquareMillimeters: area,
                           triangles: samples.count, source: "hoja", meshModified: nil, scaleFactor: estimate.factor,
                           measuredAt: Date())
    }

    public static func weightedMedian(_ values: [(h: Double, w: Double)]) -> Double {
        let sorted = values.sorted { $0.h < $1.h }
        let half = sorted.reduce(0) { $0 + $1.w } / 2
        var acc = 0.0
        for v in sorted {
            acc += v.w
            if acc >= half { return v.h }
        }
        return sorted.last?.h ?? 0
    }

    // MARK: - Por sesión (con caché en exports/surface_bias.json)

    nonisolated(unsafe) private static var withoutPaper: Set<String> = []
    private static let withoutPaperLock = NSLock()

    public static func url(for folder: SessionFolder) -> URL { folder.exportsDirectory.appending(path: "surface_bias.json") }

    /// La medida guardada si sigue valiendo para la malla y la escala de hoja actuales; si no, la recalcula.
    /// `nil` sin hoja, sin malla o sin bastante hoja reconstruida.
    /// - Parameter rawMesh: la malla cruda ya leída, para no volver a leer el OBJ.
    public static func measure(folder: SessionFolder, rawMesh: TriangleMesh? = nil) -> Measurement? {
        guard let manifest = try? folder.readManifest(), let estimate = manifest.markerScale,
              let objURL = ReconOutputs.objURL(for: folder) else { return nil }
        let modified = (try? objURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        let cacheURL = url(for: folder)
        if let data = try? Data(contentsOf: cacheURL), let cached = try? ScanJSON.decoder().decode(Measurement.self, from: data),
           cached.meshModified == modified, cached.scaleFactor == estimate.factor {
            return cached
        }
        // «No hay bastante hoja reconstruida» también se recuerda: si no, cada consulta volvía a leer la malla entera.
        let key = "\(objURL.path)|\(modified?.timeIntervalSince1970 ?? 0)|\(estimate.factor)"
        if withoutPaperLock.withLock({ withoutPaper.contains(key) }) { return nil }
        guard let mesh = rawMesh ?? (try? OBJReader.read(url: objURL, includeTexturing: false))?.mesh,
              var m = fromSheet(mesh: mesh, estimate: estimate) else {
            try? FileManager.default.removeItem(at: cacheURL)
            withoutPaperLock.withLock { _ = withoutPaper.insert(key) }
            return nil
        }
        m.meshModified = modified
        try? ScanJSON.encoder().encode(m).write(to: cacheURL, options: .atomic)
        return m
    }
}
