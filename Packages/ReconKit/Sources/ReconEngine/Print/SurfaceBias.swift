import Foundation
import simd
import ScanCore

/// How much RealityKit "inflates" the surface, measured where the truth is known without calipers: the calibration sheet.
///
/// The markers give the actual plane of the paper (triangulated from the photos, not from the mesh). The reconstructed mesh
/// usually includes a piece of sheet around the part; its height above that plane is the outward offset of the surface.
/// Positive = swollen surface (all outer dimensions come out larger and holes smaller).
public enum SurfaceBias {
    public struct Measurement: Codable, Sendable, Equatable {
        /// Median outward offset of the reconstructed surface, in mm (positive = swollen).
        public var millimeters: Double
        /// Robust spread (1.4826 · MAD), mm.
        public var spreadMillimeters: Double
        /// Sheet area measured, mm².
        public var areaSquareMillimeters: Double
        public var triangles: Int
        /// Where it comes from: "sheet".
        public var source: String
        /// Mesh and scale it was measured with (to know whether it is still valid).
        public var meshModified: Date?
        public var scaleFactor: Double
        public var measuredAt: Date
    }

    public struct Options: Sendable {
        /// Only triangles closer than this to the paper plane (mm).
        public var maxHeight = 2.0
        /// Maximum angle between the triangle normal and the paper's.
        public var maxTiltDegrees = 25.0
        /// Margin around the part footprint (mm): the foot of the part blends into the sheet.
        public var footprintMargin = 6.0
        /// Margin along the mesh border (mm): where RealityKit cuts the box to reconstruct, the paper frays.
        public var edgeMargin = 6.0
        /// Height above the paper from which a vertex is "part" (mm).
        public var partHeight = 1.5
        /// Minimum measured area to trust it (mm²): ~4 × 4 cm.
        public var minArea = 1500.0
        public var minTriangles = 150
        public init() {}
    }

    /// Measures on the raw mesh (model coordinates, before cropping) with the sheet estimate.
    public static func fromSheet(mesh: TriangleMesh, estimate: MarkerScaleEstimate, options: Options = Options()) -> Measurement? {
        let k = 1000 * estimate.factor
        guard k > 0, estimate.sheetTranslationMillimeters.count == 3, estimate.residualRMSMillimeters < 3,
              mesh.triangleCount > 0 else { return nil }
        let rotation = estimate.rotation
        let t = SIMD3(estimate.sheetTranslationMillimeters[0], estimate.sheetTranslationMillimeters[1],
                      estimate.sheetTranslationMillimeters[2])
        func toSheet(_ p: SIMD3<Float>) -> SIMD3<Double> { rotation.act(k * SIMD3<Double>(p)) + t }
        let up = simd_normalize(rotation.inverse.act(SIMD3<Double>(0, 0, 1)))

        // Part footprint seen from above (2 mm cells), with margin.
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

        // Mesh border (edges with a single triangle), with margin.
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

        // Inside the paper (what A4 and Letter have in common: 210 × 279 mm, with margin) and outside the footprint.
        let halfW = 105.0 - 4, halfH = 139.7 - 4
        let minCos = cos(options.maxTiltDegrees * .pi / 180)
        var samples: [(h: Double, w: Double)] = []
        for tIndex in 0..<mesh.triangleCount {
            let (a, b, c) = mesh.triangle(tIndex)
            let cross = SIMD3<Double>(simd_cross(b - a, c - a))
            let len = simd_length(cross)
            guard len > 0 else { continue }
            // The orientation of the sheet in the mesh does not matter: "out" of the paper is always upward.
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
                           triangles: samples.count, source: "sheet", meshModified: nil, scaleFactor: estimate.factor,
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

    // MARK: - Per session (cached in exports/surface_bias.json)

    nonisolated(unsafe) private static var withoutPaper: Set<String> = []
    private static let withoutPaperLock = NSLock()

    public static func url(for folder: SessionFolder) -> URL { folder.exportsDirectory.appending(path: "surface_bias.json") }

    /// The saved measurement if it is still valid for the current mesh and sheet scale; otherwise, recomputes it. `nil`
    /// without a sheet, without a mesh or without enough reconstructed sheet.
    /// - Parameter rawMesh: the raw mesh already read, so as not to read the OBJ again.
    public static func measure(folder: SessionFolder, rawMesh: TriangleMesh? = nil) -> Measurement? {
        guard let manifest = try? folder.readManifest(), let estimate = manifest.markerScale,
              let objURL = ReconOutputs.objURL(for: folder) else { return nil }
        let modified = (try? objURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        let cacheURL = url(for: folder)
        if let data = try? Data(contentsOf: cacheURL), let cached = try? ScanJSON.decoder().decode(Measurement.self, from: data),
           cached.meshModified == modified, cached.scaleFactor == estimate.factor {
            return cached
        }
        // "Not enough reconstructed sheet" is also remembered: otherwise, every query read the whole mesh again.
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
