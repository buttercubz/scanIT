import Foundation
import ScanCore
import simd

/// Sistema de la pieza para imprimir: milímetros, Z arriba, centrada en XY y apoyada en Z = 0.
/// Es exactamente el sistema del STL exportado, así que las coordenadas del diagnóstico y del STL coinciden.
///
/// Con escala por hoja de calibración, la pieza queda orientada como estaba sobre la hoja; si no, se gira de
/// Y arriba (RealityKit) a Z arriba.
public struct PartFrame: Sendable {
    public var rotation: simd_quatd
    /// Milímetros por unidad del modelo (1000 × factor).
    public var scale: Double
    public var translation: SIMD3<Double>
    public var factor: Double
    public var source: ScaleSource
    public var alignedToSheet: Bool
    /// Orientada con la vertical real que midió ARKit: queda apoyada como estaba sobre la mesa.
    public var alignedToTable = false

    public func apply(_ p: SIMD3<Double>) -> SIMD3<Double> { rotation.act(p * scale) + translation }
    public func apply(_ p: SIMD3<Float>) -> SIMD3<Double> { apply(SIMD3<Double>(p)) }
    public func direction(_ d: SIMD3<Double>) -> SIMD3<Double> { rotation.act(d) }

    /// Sistema de la pieza (mm) → coordenadas del modelo (para guardar referencias como la calibración).
    public func inverse(_ p: SIMD3<Double>) -> SIMD3<Double> { rotation.inverse.act(p - translation) / scale }

    public func transform(_ mesh: TriangleMesh) -> TriangleMesh {
        TriangleMesh(positions: mesh.positions.map { SIMD3<Float>(apply($0)) }, indices: mesh.indices)
    }

    /// Y arriba → Z arriba: +90° sobre X, (x, y, z) → (x, −z, y).
    public static let yUpToZUp = simd_quatd(angle: .pi / 2, axis: [1, 0, 0])

    /// - Parameter tableUp: vertical real de la mesa en el sistema del modelo (captura guiada con ARKit). Sin hoja,
    ///   la pieza se orienta con ella en vez de suponer que la Y de RealityKit es la vertical.
    public static func make(manifest: SessionManifest, mesh: TriangleMesh, factorOverride: Double? = nil,
                            alignToSheet: Bool? = nil, convertYUpToZUp: Bool = true, placeOnBed: Bool = true,
                            tableUp: SIMD3<Double>? = nil) -> PartFrame {
        let (factor, source) = factorOverride.map { ($0, ScaleSource.caliper) } ?? manifest.effectiveScale
        // Sin indicación expresa manda lo guardado en la sesión: STL y diagnóstico coinciden siempre.
        let align = (alignToSheet ?? manifest.alignToSheet ?? true) && manifest.markerScale != nil
        let useTable = !align && convertYUpToZUp && tableUp.map { simd_length($0) > 0.5 } == true
        let rotation = align ? manifest.markerScale!.rotation
            : useTable ? simd_quatd(from: simd_normalize(tableUp!), to: SIMD3(0, 0, 1))
            : convertYUpToZUp ? yUpToZUp : simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)
        var frame = PartFrame(rotation: rotation, scale: 1000 * factor, translation: .zero, factor: factor,
                              source: source, alignedToSheet: align)
        frame.alignedToTable = useTable
        if placeOnBed, !mesh.positions.isEmpty {
            var lo = SIMD3<Double>(repeating: .infinity), hi = -lo
            for v in mesh.positions {
                let q = frame.apply(v)
                lo = simd_min(lo, q)
                hi = simd_max(hi, q)
            }
            frame.translation = SIMD3(-(lo.x + hi.x) / 2, -(lo.y + hi.y) / 2, -lo.z)
        }
        return frame
    }
}
