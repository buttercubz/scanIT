import Foundation
import ScanCore
import simd

/// Los puntos que midió la profundidad de cada foto (TrueDepth, LiDAR o estéreo), llevados al modelo con la pose de la
/// foto en la reconstrucción: se ve qué captó el sensor y si cae sobre la malla.
public struct DepthPointCloud: Sendable {
    /// Grupo de color por distancia a la malla.
    public enum Band: Int, Sendable, CaseIterable {
        /// ≤ 1 mm: sobre la superficie.
        case onSurface
        /// 1–3 mm.
        case near
        /// 3–8 mm.
        case off
        /// > 8 mm: lo que no es la pieza (mesa, hoja) o ruido.
        case background
    }

    public var points: [SIMD3<Float>] = []
    public var bands: [Band] = []
    public var shots = 0
    public var sources: [DepthSource] = []
    /// Factor (metros por unidad del modelo) con que se colocaron los puntos y su diferencia con la escala vigente.
    public var metersPerUnit = 0.0
    public var differenceFromCurrentScale: Double?
    /// Mediana de la distancia a la malla (mm) de los puntos sobre la pieza (los tres primeros grupos).
    public var medianDistanceMillimeters: Double?

    public func count(_ band: Band) -> Int { bands.filter { $0 == band }.count }
}

public enum DepthPoints {
    public static let bandLimitsMillimeters: [Double] = [1, 3, 8]

    /// - Parameters:
    ///   - stride: uno de cada `stride` píxeles del mapa en cada eje (480 × 640 → 80 × 107 con 6).
    ///   - maxPoints: tope para el visor; si se pasa, se reparte por igual.
    public static func load(folder: SessionFolder, stride: Int = 6, maxPoints: Int = 120_000) -> DepthPointCloud? {
        guard let manifest = try? folder.readManifest(),
              let raw = try? Data(contentsOf: folder.posesURL),
              let poses = try? ScanJSON.decoder().decode(PoseFile.self, from: raw).posesByID,
              let mesh = ReconOutputs.objURL(for: folder).flatMap({ try? OBJReader.read(url: $0).mesh }),
              !mesh.indices.isEmpty else { return nil }
        let shots = manifest.shots.filter { !$0.excluded && $0.depthFile != nil && $0.intrinsics != nil && poses[$0.index] != nil }
        guard !shots.isEmpty else { return nil }

        // Escala: la que la propia profundidad ajustó (así se ve la forma que midió); si no hay, la vigente.
        let current = manifest.effectiveScale
        let metersPerUnit = manifest.depthScale?.factor ?? current.factor
        guard metersPerUnit > 0 else { return nil }
        let millimetersPerUnit = (current.source == .none ? metersPerUnit : current.factor) * 1000
        let convention = manifest.markerScale?.convention ?? .openGL
        let trueDepth = shots.contains { $0.depthSource == .truedepth }
            ? DepthEncodingCheck.trueDepthEncoding(folder: folder, manifest: manifest).encoding : .meters

        // Solo lo que cae cerca de la pieza: su caja con un margen de un 25 % del radio (algo de mesa alrededor).
        let b = mesh.bounds
        let margin = simd_length(b.max - b.min) / 2 * 0.25
        let lo = b.min - SIMD3(repeating: margin), hi = b.max + SIMD3(repeating: margin)

        var cloud = DepthPointCloud()
        cloud.metersPerUnit = metersPerUnit
        if current.source != .none, manifest.depthScale != nil { cloud.differenceFromCurrentScale = metersPerUnit / current.factor - 1 }
        var sources = Set<DepthSource>()
        for shot in shots {
            if Task.isCancelled { return nil }
            guard let pose = poses[shot.index], let k = shot.intrinsics, let file = shot.depthFile,
                  let url = try? folder.resolve(file),
                  let (values, w, h) = try? AuxiliaryImageIO.readDepthMeters(
                    from: url, encoding: DepthEncodingCheck.encoding(of: shot, trueDepth: trueDepth)) else { continue }
            let kk = k.scaled(to: PixelSize(width: w, height: h))
            let (fx, fy, cx, cy) = (Float(kk.fx), Float(kk.fy), Float(kk.cx), Float(kk.cy))
            let q = pose.quaternion
            var added = 0
            for v in Swift.stride(from: stride / 2, to: h, by: stride) {
                for u in Swift.stride(from: stride / 2, to: w, by: stride) {
                    let d = values[v * w + u]
                    guard d.isFinite, d > 0.05, d < 5 else { continue }
                    let p = pose.translation + q.act(convention.ray(u: Float(u), v: Float(v), fx: fx, fy: fy, cx: cx, cy: cy))
                        * Float(Double(d) / metersPerUnit)
                    guard all(p .>= lo), all(p .<= hi) else { continue }
                    cloud.points.append(p)
                    added += 1
                }
            }
            if added > 0 {
                cloud.shots += 1
                sources.insert(manifest.depthSource(of: shot))
            }
        }
        guard !cloud.points.isEmpty else { return nil }
        if cloud.points.count > maxPoints {
            let step = Double(cloud.points.count) / Double(maxPoints)
            cloud.points = (0..<maxPoints).map { cloud.points[Int(Double($0) * step)] }
        }
        cloud.sources = DepthSource.allCases.filter(sources.contains)

        // Distancia de cada punto a la malla, en mm de la escala vigente.
        let grid = ClosestPointGrid(positions: mesh.positions.map(SIMD3<Double>.init), indices: mesh.indices)
        let limit = bandLimitsMillimeters.last! / millimetersPerUnit
        var onPart: [Double] = []
        cloud.bands = cloud.points.map { p in
            guard let hit = grid.closest(to: SIMD3<Double>(p), maxDistance: limit) else { return .background }
            let mm = hit.distance * millimetersPerUnit
            onPart.append(mm)
            return mm <= bandLimitsMillimeters[0] ? .onSurface : mm <= bandLimitsMillimeters[1] ? .near : .off
        }
        if !onPart.isEmpty { cloud.medianDistanceMillimeters = onPart.sorted()[onPart.count / 2] }
        return cloud
    }
}
