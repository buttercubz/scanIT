import Foundation
import simd

/// Minimal indexed mesh in model coordinates (RealityKit meters, Y up).
public struct TriangleMesh: Sendable {
    public var positions: [SIMD3<Float>]
    /// Three indices per triangle.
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
        guard indices.count % 3 == 0 else { throw ScanCoreError.malformedMesh("indices not a multiple of 3") }
        let n = UInt32(positions.count)
        if let bad = indices.first(where: { $0 >= n }) {
            throw ScanCoreError.malformedMesh("index \(bad) out of range (\(n) vertices)")
        }
        // A `nan` or a `1e39` in the OBJ would make a conversion to integer trap later on.
        if positions.contains(where: { !($0.x.isFinite && $0.y.isFinite && $0.z.isFinite) }) {
            throw ScanCoreError.malformedMesh("there are vertices with non-finite coordinates")
        }
    }

    /// Uniform scale (for testing and for applying calibration factors).
    public func scaled(by s: Float) -> TriangleMesh {
        TriangleMesh(positions: positions.map { $0 * s }, indices: indices)
    }
}

/// Camera pose of `PhotogrammetrySession.Pose`: camera → model world.
public struct CameraPose: Codable, Sendable, Equatable {
    public var translation: SIMD3<Float>
    /// Quaternion (ix, iy, iz, r).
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
