import Foundation
import simd

/// Malla indexada mínima en coordenadas del modelo (metros de RealityKit, Y arriba).
public struct TriangleMesh: Sendable {
    public var positions: [SIMD3<Float>]
    /// Tres índices por triángulo.
    public var indices: [UInt32]

    public init(positions: [SIMD3<Float>], indices: [UInt32]) {
        self.positions = positions
        self.indices = indices
    }

    public var triangleCount: Int { indices.count / 3 }

    public func triangle(_ t: Int) -> (SIMD3<Float>, SIMD3<Float>, SIMD3<Float>) {
        (positions[Int(indices[3 * t])], positions[Int(indices[3 * t + 1])], positions[Int(indices[3 * t + 2])])
    }

    public var bounds: (min: SIMD3<Float>, max: SIMD3<Float>) {
        guard var lo = positions.first else { return (.zero, .zero) }
        var hi = lo
        for p in positions {
            lo = simd_min(lo, p)
            hi = simd_max(hi, p)
        }
        return (lo, hi)
    }

    public func validate() throws {
        guard indices.count % 3 == 0 else { throw ScanCoreError.malformedMesh("índices no múltiplo de 3") }
        let n = UInt32(positions.count)
        if let bad = indices.first(where: { $0 >= n }) {
            throw ScanCoreError.malformedMesh("índice \(bad) fuera de rango (\(n) vértices)")
        }
        // Un `nan` o un `1e39` en el OBJ harían saltar una conversión a entero más adelante.
        if positions.contains(where: { !($0.x.isFinite && $0.y.isFinite && $0.z.isFinite) }) {
            throw ScanCoreError.malformedMesh("hay vértices con coordenadas no finitas")
        }
    }

    /// Escala uniforme (para probar y para aplicar factores de calibración).
    public func scaled(by s: Float) -> TriangleMesh {
        TriangleMesh(positions: positions.map { $0 * s }, indices: indices)
    }
}

/// Pose de cámara de `PhotogrammetrySession.Pose`: cámara → mundo del modelo.
public struct CameraPose: Codable, Sendable, Equatable {
    public var translation: SIMD3<Float>
    /// Cuaternión (ix, iy, iz, r).
    public var rotation: SIMD4<Float>

    public init(translation: SIMD3<Float>, rotation: simd_quatf) {
        self.translation = translation
        self.rotation = rotation.vector
    }

    public var quaternion: simd_quatf { simd_quatf(vector: rotation) }
}

/// `exports/poses.json`
public struct PoseFile: Codable, Sendable {
    public struct Entry: Codable, Sendable {
        public var id: Int
        public var pose: CameraPose
        public var imageFile: String?

        public init(id: Int, pose: CameraPose, imageFile: String? = nil) {
            self.id = id
            self.pose = pose
            self.imageFile = imageFile
        }
    }

    public var entries: [Entry]

    public init(entries: [Entry]) { self.entries = entries.sorted { $0.id < $1.id } }

    public var posesByID: [Int: CameraPose] {
        Dictionary(entries.map { ($0.id, $0.pose) }, uniquingKeysWith: { a, _ in a })
    }
}
