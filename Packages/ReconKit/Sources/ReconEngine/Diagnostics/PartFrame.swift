import Foundation
import ScanCore
import simd

/// Part coordinate system for printing: millimeters, Z up, centered in XY and resting on Z = 0. It is exactly the system of
/// the exported STL, so the coordinates in the diagnosis and in the STL match.
///
/// With calibration-sheet scale, the part is oriented as it stood on the sheet; otherwise it is rotated from Y up
/// (RealityKit) to Z up.
public struct PartFrame: Sendable {
    public var rotation: simd_quatd
    /// Millimeters per model unit (1000 × factor).
    public var scale: Double
    public var translation: SIMD3<Double>
    public var factor: Double
    public var source: ScaleSource
    public var alignedToSheet: Bool
    /// Oriented with the real vertical measured by ARKit: it rests as it stood on the table.
    public var alignedToTable = false

    public func apply(_ p: SIMD3<Double>) -> SIMD3<Double> { rotation.act(p * scale) + translation }
    public func apply(_ p: SIMD3<Float>) -> SIMD3<Double> { apply(SIMD3<Double>(p)) }
    public func direction(_ d: SIMD3<Double>) -> SIMD3<Double> { rotation.act(d) }

    /// Part system (mm) → model coordinates (to store references such as the calibration).
    public func inverse(_ p: SIMD3<Double>) -> SIMD3<Double> { rotation.inverse.act(p - translation) / scale }

    public func transform(_ mesh: TriangleMesh) -> TriangleMesh {
        TriangleMesh(positions: mesh.positions.map { SIMD3<Float>(apply($0)) }, indices: mesh.indices)
    }

    /// Y up → Z up: +90° about X, (x, y, z) → (x, −z, y).
    public static let yUpToZUp = simd_quatd(angle: .pi / 2, axis: [1, 0, 0])

    /// - Parameter tableUp: real vertical of the table in the model system (guided capture with ARKit). Without a sheet,
    ///   the part is oriented with it instead of assuming that RealityKit's Y is the vertical.
    public static func make(manifest: SessionManifest, mesh: TriangleMesh, factorOverride: Double? = nil,
                            alignToSheet: Bool? = nil, convertYUpToZUp: Bool = true, placeOnBed: Bool = true,
                            tableUp: SIMD3<Double>? = nil) -> PartFrame {
        let (factor, source) = factorOverride.map { ($0, ScaleSource.caliper) } ?? manifest.effectiveScale
        // Unless explicitly stated otherwise, what is saved in the session rules: STL and diagnosis always match.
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
